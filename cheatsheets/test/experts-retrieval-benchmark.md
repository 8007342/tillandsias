---
tags: [experts, retrieval, benchmark, ranking, rank-score, config-data, embeddings]
languages: [lua]
since: 2026-12-19
last_verified: 2026-12-19
sources:
  - plan/index.d/20261219t064049z-2964-b9pq-memo.yaml order:2964-b9pq
  - plan/index.d/20261219t045112z-2960-yzyf-memo.yaml order:2960-yzyf
  - plan/index.d/20261219t064049z-2964-b9pq-memo.yaml order:2964-vjgc
  - https://huggingface.co/Qwen/Qwen3-Embedding-0.6B
  - https://doi.org/10.1145/1571941.1572114
  - https://doi.org/10.1561/1500000019
  - https://doi.org/10.1145/3596512
authority: medium
status: current
tier: bundled
summary_generated_by: hand-curated
bundled_into_image: true
committed_for_project: true
---

# Experts retrieval benchmark (config data vs code/prose)

@trace spec:forge-environment-discoverability, order:2964-b9pq, order:2964-vjgc

**Version baseline**: `tillandsias-plan experts-retrieve` at linux-next 4c84c88eb + the `rank_score` field; embedder Qwen3-Embedding-0.6B-GGUF
**Use when**: changing how `experts-retrieve` chunks, scores or orders hits, and you need to know whether the change moves config-data and prose questions the right way, not just the one question you are tuning for.

## Provenance

- Derived, project-local: the panel and its baseline come from orders 2960-yzyf (PR #2573, closed) and 2964-b9pq. These are measurements on this repository, not upstream claims.
- The embedder is Qwen3-Embedding-0.6B: <https://huggingface.co/Qwen/Qwen3-Embedding-0.6B>.

## Quick reference

| Item | Value |
|---|---|
| Script | `scripts/lua/test-experts-config-data-panel.lua` |
| Binding | **none**: it is a benchmark, not a litmus. The default verdict is `ok` with one arm per question that ran |
| Strict mode | `EXPERTS_PANEL_STRICT=1`: each question must pass (what a binding would run) |
| Lexical A/B | `TILLANDSIAS_RETRIEVE_LEXICAL=0` turns the BM25 channel off for the run |
| Ordering A/B | `TILLANDSIAS_RETRIEVE_ORDER=rrf` orders hits by normalized RRF x authority (opt-in, 2964-vjgc); `rank_score` then reports that value |
| Pass rule | class questions: the expected class is FIRST and its margin is >= 0.03. Span questions (Q13, Q14): the target span is within the top N (3 and 8) |
| Margin | `rank_score` (score x #2551 authority) of the best expected-class hit minus the best other-class hit in the top 8. `*` = no other-class hit in the top 8 |
| Classes | `data` = a .json/.tsv chunk whose key path has no `_` segment; `prose` = everything else (a `_why` note is prose); `span` (Q13, Q14) = a hit overlapping the target lines; `roles` (Q15) = `images/default/local-models-roles.json` |

## Running it

```bash
# the plan binary built from this tree
cargo build --release -p tillandsias-plan
export TILLANDSIAS_PLAN_BIN=$PWD/target/release/tillandsias-plan
# an OpenAI-style embeddings endpoint serving Qwen3-Embedding-0.6B-GGUF
export EXPERTS_FIXTURE_EMBED_ENDPOINT=http://localhost:13305/api/v1
"$TILLANDSIAS_PLAN_BIN" script run scripts/lua/test-experts-config-data-panel.lua | grep '^panel'
```

On a Linux host whose Lemonade runs only inside `tillandsias-dev-inference`
(13305 is not published), run a throwaway HTTP shim on a host port that relays
each POST with `podman exec -i tillandsias-dev-inference curl ... http://localhost:13305<path>`,
point `EXPERTS_FIXTURE_EMBED_ENDPOINT` at `http://localhost:<port>/api/v1`, and
stop the shim afterwards. Without an endpoint the script skips by name.

The last line is the summary:
`panel: summary pass=<p>/15 fail=<f> min_margin=<m> failing=<Q,..> retrieve_ms_total=<ms> lexical=<default|off>`.

## Baseline (trunk, 2026-12-19)

linux-next 4c84c88eb plus the `rank_score` field, Qwen3-Embedding-0.6B-GGUF,
lexical channel at its default. **pass=10/15**, failing Q3, Q10, Q11, Q13, Q15.
With `TILLANDSIAS_RETRIEVE_LEXICAL=0` the pass/fail set is the same.

| Q | want | won | margin | first hit (rank_score) | question |
|---|---|---|---|---|---|
| 1 | data | data | +0.092 | roles.json `profiles.linux-cuda.chat_ctx_size` (0.768) | chat_ctx_size for Qwen4 on linux-cuda |
| 2 | data | data | +0.074 | roles.json `profiles.windows-small.max_resident` (0.672) | DELEGATE role on windows-small |
| 3 | data | prose | **-0.106** | roles.json `_kv_mib_per_1k_f16_why` (0.854) | MiB of KV cache per 1k tokens (kv_mib_per_1k_f16) |
| 4 | data | data | +0.038 | roles.json `profiles.linux-small-npu.first_turn_tokens` (0.654) | first_turn_tokens floor on linux-cuda |
| 5 | data | data | +0.081 | roles.json `profiles.linux-cuda.param_sets.bea59a271997` (0.743) | ngl of the Qwen3-4B classifier on linux-cuda |
| 6 | data | data | +0.090 | roles.json `profiles.linux-cuda.param_sets.47a6e3b6dd17` (0.686) | EMBED model on linux-cuda |
| 7 | data | data | +0.038 | roles.json `profiles.windows-small.first_turn_prompt` (0.683) | slim first_turn_prompt on windows-small |
| 8 | data | data | +0.759* | roles.json `profiles.windows.param_sets` (0.759) | ctx_size, np, ngl of Qwen3-4B-Instruct-2507 |
| 9 | prose | prose | +0.089 | lemonade-lane.sh `tillandsias_lemonade_cuda_residency` (0.714) | how the lane applies param sets |
| 10 | prose | data | **-0.013** | opencode config.json `agent.Router LemonadeLocal.description` (0.643) | how the router picks without a classifier |
| 11 | prose | data | **-0.086** | roles.json `profiles.linux-cuda.param_sets.bea59a271997` (0.620) | why the classifier runs on the CPU |
| 12 | prose | prose | +0.663* | lemonade-lane.sh `tillandsias_lemonade_reapply_tick` (0.663) | how re-apply is throttled after a failure |
| 13 | span (top 3) | **#4** | -0.018 | multi-host-development.yaml `multi_host_development.purpose` (0.671) | Which branch do Linux hosts checkpoint to? (target methodology/multi-host-development.yaml:75-79) |
| 14 | span (top 8) | #8 | -0.098 | the same | the same question (target AGENTS.md:122-134) |
| 15 | roles | other | **-0.088** | lib-local-models.sh, a 2882-23cm comment (0.775) | the experts-config-data-ranks question |

Q13 and Q14 are asked over this scratch corpus (the seven panel files plus
methodology/multi-host-development.yaml and AGENTS.md). The coordinator's
observation on a full repository index is that the platform_branches chunk is
not retrieved at all and AGENTS.md:122-134 is rank 1; memo has no full index,
so the scratch ranks (#4, #8) are the recorded baseline.

Q15 is the `litmus:experts-config-data-ranks` question asked over the panel's
larger corpus. That fixture, on its own five-file corpus, is red at the same
commit: the first hit is the same lib-local-models.sh comment at 0.774.

## Hybrid ordering: design and result (2964-vjgc)

**Sources (verified against Crossref, 2026-12-19):**

- Cormack, Clarke and Buettcher, "Reciprocal rank fusion outperforms Condorcet and individual rank learning methods", SIGIR 2009, <https://doi.org/10.1145/1571941.1572114>. RRF: `score(d) = sum 1/(k + rank_i(d))`. This repository uses k = 60 (`spec::RRF_K`), the commonly cited default. The paper's full text was not fetchable here, so the constant is not re-checked against it.
- Robertson and Zaragoza, "The Probabilistic Relevance Framework: BM25 and Beyond", Foundations and Trends in Information Retrieval, 2009, <https://doi.org/10.1561/1500000019>. BM25 with k1 = 1.2 and b = 0.75 (`spec::BM25_K1`, `spec::BM25_B`).
- Bruch, Gai and Ingber, "An Analysis of Fusion Functions for Hybrid Retrieval", ACM TOIS 2023, <https://doi.org/10.1145/3596512>. They find a tuned convex combination of scores generally beats RRF, in and out of domain, and that RRF is sensitive to its parameters. That matches the result below.

**What already existed.** Order 1822-dmwz already runs BM25 over every chunk
and fuses it with the dense list by RRF (k = 60, 50 deep). The tokenizer
already keeps compound identifiers whole and split
(`kv_mib_per_1k_f16`, then `kv`, `mib`, `per`, `1k`, `f16`). JSON and YAML
chunk texts already start with `path#key.path` or a `§` breadcrumb, so key
paths such as `profiles.linux-cuda.chat_ctx_size` are indexed both ways. Two
rules limit the fusion. First, the first 6 of 8 slots stay the dense head, so
the lexical channel only competes for the last 2 (`lexical_slots`). Second,
`above_floor_first_weighted` then re-sorts the set by cosine x authority. So
RRF decides membership but not order.

**What 2964-vjgc tried.** `spec::fused_order_values` orders the retrieved
set by normalized RRF (divided by `2/(k+1)`, so rank 1 in both lists is 1.0)
x the #2551 authority factor. The authority factors keep their place as
multipliers after fusion. On the normalized scale, canonical over pointer
(1.06/0.94) is worth several fused ranks, about as strong as it is on cosine,
where the dense distribution is flat. Membership, raw scores, floors and
coverage are unchanged. The ordering is deterministic: equal cosines are
broken by chunk index before ranking, and fused ties by best single-list rank
and then index.

**Result: worse than the default, so it is opt-in and off.**

| Q | want | default (cosine x authority) | RRF x authority |
|---|---|---|---|
| 1 | data | data +0.092 | data +0.066 |
| 2 | data | data +0.074 | **prose -0.067** (flip: `small_model_capability._doc`) |
| 3 | data | prose -0.106 | data +0.008 (now first, under the 0.03 margin) |
| 4 | data | data +0.038 | data +0.028 (falls under 0.03) |
| 5 | data | data +0.081 | data +0.075 |
| 6 | data | data +0.090 | data +0.069 |
| 7 | data | data +0.038 | data +0.032 |
| 8 | data | data +0.759* | data +0.969* |
| 9 | prose | prose +0.089 | prose +0.039 |
| 10 | prose | data -0.013 | data -0.052 |
| 11 | prose | data -0.086 | data -0.067 |
| 12 | prose | prose +0.663* | prose +0.992* |
| 13 | span top 3 | #4 | #7 |
| 14 | span top 8 | #8 | #8 |
| 15 | roles | other -0.088 | other -0.054 |
| | **pass** | **10/15** | **8/15** |

Weighting the lexical list down did not change the outcome. At lexical
weight 0.5 the result was 9/15, and at 0.25 it was also 9/15 (Q2 -0.016 and
Q3 -0.007 still fail). The standalone `experts-config-data-ranks` fixture
stays red in both modes.

**Why fusion cannot fix these questions:**

- **Q13.** The target span (`platform_branches` / `linux: linux-next`) does
  not contain "checkpoint" or "hosts". In this corpus "linux" is common, so
  its IDF is low, and the chunk is not in the BM25 top 12. It is dense #4.
  No lexical channel can rank it for words it does not contain.
- **Q10, Q11 and Q15.** The wrong winner shares the question's words in both
  channels. For Q15 it is a comment that names `first_turn_tokens`; for Q10
  and Q11 it is config data whose values name the router and the classifier.
  Agreement between the channels promotes it.
- **Q2 regresses.** The lexical channel matches "small" and "model" in a
  `_doc` note.
- **Comparing margins across modes.** The pass bar (0.03) is calibrated on
  the cosine scale. On the normalized RRF scale, adjacent ranks in both lists
  differ by about 0.008, so margins in the two modes are not equal-sized.

**Latency (memo, 622-chunk scratch index, 21 calls each).** Each call embeds
the query through the podman relay, which costs a median of 96 ms. Totals:
lexical off 151.9 ms, default 152.5 ms, RRF ordering 155.0 ms. On this scale
BM25 and the fusion add at most about 3 ms.

**Binding.** The panel and the fixture stay UNBOUND. The rule was to bind only
when all questions clear with a margin of at least 0.03 and no flips; neither
mode clears it.

## Common pitfalls

- **Tuning to one question.** 2960-yzyf's key boost cleared Q5-style questions
  and missed the fixture (0.670 x 1.15 < 0.774). Report the whole table.
- **Reading `*` margins as wins by a mile.** They only mean the other class
  never reached the top 8.
- **A stale plan binary.** The script runs `spec-index` and `experts-retrieve`
  from `TILLANDSIAS_PLAN_BIN` (or the probed binary). Rebuild before measuring.
- **Margins move between commits and embedder builds.** Q10 read -0.044 on
  the 2960-yzyf branch and -0.013 here. Compare runs at one commit and embedder.
