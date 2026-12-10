# Context windows for local coding agents: best practices

Researched 2026-12-10. Every source below was opened, except where the text says "search summary only".
Labels: **[source]** code read at the stated tag; **[docs]** vendor documentation; **[card]** model card or config; **[paper]**; **[blog]**; **[computed]** arithmetic here from cited inputs; **[ours]** figures supplied with the task; **[judgment]** recommendation, not a measurement.

Versions read: llama.cpp `b12973`; OpenCode `v1.19.6` (the `packages/opencode` session path; `packages/core` holds a newer V2 path with other constants, see 3.1); Lemonade `main` at `ae63fd8a` (latest release v2026.50.10; our installed version was not checked). Codex, Qwen Code, Goose, Cline and Aider were read on their default branches.

## 1. Recommended numbers

| | 24 GB GPU + 62 GB RAM | 16 GB Mac | 32k-context hosts |
|---|---|---|---|
| Coder model | Qwen4-35B-A3B Q4 | 4B-class | whatever is installed |
| Per-slot context | **65,536** | **32,768** | **32,768** |
| Server flags | `-c 131072 --parallel 2 --kv-unified --kv-unified-per-slot 65536` | `-c 32768 --parallel 1` | `-c 32768 --parallel 1` |
| OpenCode `limit.context` | 65536 | 32768 | 32768 |
| OpenCode `limit.output` (output reserve) | **8192** | **4096** | **4096** |
| OpenCode `limit.input` / `compaction.reserved` | omit both at first; later 56000 / 6000 | 28000 / 4000 | 28000 / 4000 |
| Compaction trigger | **57,344 now; 50,000** once the first turn is <=16k | **24,000** | **24,000** |
| `compaction.preserve_recent_tokens` | 6000 | 3000 | 3000 |
| Tool-output cap (`tool_output.max_bytes`) | **16384** (about 4-5k tokens) | **8192** (about 2k) | **8192** |
| First-turn budget | **<=12k, hard cap 16k** | **<=8k** | **<=8k** |
| Router (4B) context on the same GPU | **16,384**, parallel 1-2 | n/a | n/a |

The table is [judgment] built on the arithmetic below. Reasons:

- **24 GB: latency binds, not VRAM or (per the vendor's numbers) recall.** KV for this model is about 1 GiB per 64k tokens (section 5). At our 300 tok/s a cold 57k prompt takes 191 s; 128k would take 437 s. Raise the slot to 98k-128k only after measuring a better prompt speed.
- **Why 57,344 now.** After a compaction the session holds first turn + summary + kept tail: 31.6k + about 4k + 6k = about 41.6k. A 50k trigger would leave 8k, about 8 calls at the observed (43k-31.6k)/12 = 0.95k per call, before compacting again. 57,344 leaves about 16 calls. With a 12k first turn a 50k trigger leaves 28k.
- **32k tiers cannot run today's first turn.** 31.6k of input leaves 1.1k of a 32,768 window. Cutting the first turn is a precondition there, not an optimisation.
- **16 GB Mac.** Unsloth lists 4-bit Qwen4-35B-A3B at 21-25 GB and 3-bit at 17-19 GB of RAM+VRAM [docs], so a 4B-class model is the safe default. Qwen3-4B is native to 32,768 [card]; KV is 4.5 GiB at f16 or 2.4 GiB at q8_0 [computed].
- **Floor-tier laptops.** Same 32k settings if they run a model at all. If measured prompt speed is under 100 tok/s, an 8k first turn already costs over 80 s: send coding turns to the GPU host.

Two traps when applying this:

1. **Set `limit.output` explicitly.** With `limit.context: 65536` alone, OpenCode reserves 32,000 and compacts at 33,536, just above our 31.6k first turn: a compaction loop.
2. **`compaction.reserved` is ignored unless `limit.input` is set.** The docs do not say so.

### Measure here before treating as settled
1. llama-bench prompt-speed sweep: `-ub` 512/1024/2048/4096 (`-b` = `-ub`) against `--n-cpu-moe` 36/32/28/24.
2. `timings.cache_n` on turns 2..N. If `cache_n` is far below the previous prompt, checkpoints are failing (section 4.4).
3. Free VRAM after the router's context is shrunk.
4. Share of replies with `finish_reason: length` at 8192 output. Qwen recommends far larger outputs, and reasoning counts toward it.
5. Token count of each MCP server's schemas, via `/tokenize`.
6. Compactions per task. More than 2 per hour means the first turn is still too big.
7. Coding success at 32k/64k/128k on our own tasks. No published result covers this model at Q4 on agentic coding.

### Config sketch (24 GB tier)
```json
{
  "provider": { "local": { "models": { "coder": {
    "limit": { "context": 65536, "output": 8192 } } } } },
  "compaction": { "auto": true, "prune": false, "preserve_recent_tokens": 6000 },
  "tool_output": { "max_lines": 400, "max_bytes": 16384 },
  "tools": { "<rarely-used-mcp>*": false }
}
```
Keys verified in the v1.19.6 schema [source]; not run here.

## 2. Effective versus advertised context

### 2.1 What the model makers say
- **Qwen4-35B-A3B** [card, Dec 2026]: "Context Length: 1,048,576 natively." `rope_type: default`, so no YaRN. It recommends, "within the 1M context length", up to 262,144 reasoning and 131,072 response tokens. No minimum context is given. `preserve_thinking` is on by default, so earlier reasoning stays in context.
- **Qwen3.6-35B-A3B** [card]: "we advise maintaining a context length of at least 128K tokens to preserve thinking capabilities." Native 262,144. **This disagrees with our 64k.** The Qwen4 card does not repeat it.
- **Qwen3-4B** [card]: "32,768 natively and 131,072 tokens with YaRN". `max_position_embeddings` is 40,960, which the card explains as 32,768 output plus 8,192 prompt. YaRN below 32k "may potentially degrade model performance"; for 65,536 use factor 2.0. **So 65,536 on Qwen3-4B without YaRN is out of spec**, and llama-server caps each slot at the model's training context anyway (4.1).
- **Qwen3-Embedding-4B** [card]: 32k.

### 2.2 Evidence on degradation

| Source | Finding | Limits |
|---|---|---|
| NoLiMa [paper, 2025] | "At 32K ... 11 [of 13] models drop below 50% of their strong short-length baselines" | Older models; no literal overlap |
| RULER [paper, 2024] | "only half of them can maintain satisfactory performance at the length of 32K" | 17 older models |
| LongCodeBench [paper, 2025] | "from 29% to 3% for Claude 3.5 Sonnet, or from 70.2% to 40% for Qwen2.5" | Code, up to 1M tokens; older models |
| Lost in the Middle [paper, 2023] | Best when relevant text is "at the beginning or end" | Older models |
| Context Rot, Chroma [vendor report, 2025] | 18 models; "performance consistently degrades with increasing input length"; distractors make it worse | Chroma sells retrieval. Its Qwen3 runs used YaRN |
| **Qwen3.8-Next report [paper, Aug 2026]** | With QSA: RULER 99.89 up to 128K, 99.62 at 128-256K, 93.00 at 512K-1M. 8-needle MRCR 95.98 at 128K, 93.00 at 256K, **40.53 at 512K, 26.44 at 1M** | Vendor-run; the 125B sibling architecture, not our 35B at Q4; synthetic retrieval |
| Benchmarks Are Surprisingly Compaction-Friendly [paper, Nov 2026] | **Run in OpenCode.** Thresholds of 160K-380K made no measurable difference for two 1M models; GPT-5.3-Codex fell from about 0.60 to 0.38 on PaperBench at 160K. The first summary drops about a third of a task's anti-cheating rules | Frontier models; nothing below 160K |

**Implication.** Sources conflict. Older independent work says be careful past 32K. Qwen's own table says retrieval in this architecture holds to 256K and collapses by 512K, so the advertised 1M is not an effective 1M even by the vendor's numbers. 64k is inside every vendor-stated safe range and is set by speed. Compacting very early also costs: each compaction can lose rules. **Keep rules in a file that is re-sent every turn (system prompt or instructions), never only in conversation.**

## 3. Auto-compaction: what the tools do

### 3.1 OpenCode 1.19.6 [source]
From `packages/opencode/src/session/overflow.ts`:
```ts
if (context === 0) return 0
const reserved = cfg.compaction?.reserved ?? Math.min(20_000, maxOutputTokens(model))
return model.limit.input ? Math.max(0, model.limit.input - reserved)
                         : Math.max(0, context - maxOutputTokens(model))
```
- `maxOutputTokens` is `min(limit.output, 32000) || 32000`: a missing output limit becomes 32,000.
- `isOverflow` returns false when `limit.context === 0`. Custom models with no `limit` get 0. **This is why our sessions never auto-compacted.**
- The test uses provider-reported usage (input + output + cache) after a finished step, not an estimate. The next prompt can still overshoot by that step's tool output.
- **Fallback:** a recognised overflow *error* also triggers compaction, even without `limit`. Recognised: HTTP 413, `error.code == "context_length_exceeded"`, or text such as "exceeds the available context size". **A router refusal in any other wording gets no compaction.** Not recognised: llama.cpp's "Context size has been exceeded."
- With no `limit`, usable is 0, so that fallback keeps only 2,000 tokens of recent turns. Normal default: 25% of usable, clamped to 2,000-15,000.
- Compaction uses the hidden `compaction` agent: its own model if set, else the session's. The request has no tools and no system prompt, so it shares no prefix with the session and is ingested cold. Tool results in it are cut to 2,000 characters.
- `prune` defaults to **false**. If on, it protects the newest 40,000 tokens of tool output and acts only if it frees over 20,000. **At 64k it will almost never fire.** It also rewrites history, breaking the prefix cache.
- Tool output: 2,000 lines or 50 KB (about 12k+ tokens), then saved to a file with a hint. `tool_output.max_lines/max_bytes` change it. The `read` tool has its own hard-coded 2,000-line/50 KB cap.
- The newer V2 code in `packages/core` uses `buffer` 20,000 and keep 8,000: re-check on upgrade.
- Docs [docs]: "The `limit` fields allow OpenCode to understand how much context you have left."

### 3.2 Other tools

| Tool | Trigger | Source |
|---|---|---|
| Claude Code | Near the window limit; on current 1M models the default window is 400K and compaction "runs at about 367K", "for the best cost and performance". `/autocompact 1M` compacts at about 967K. Minimum window 100K | [docs] |
| Codex CLI | 90% of the window by default, and clamped to at most 90%; usable window 95% | [source] |
| Qwen Code | `min(0.85 x window, window - 20,000 - 13,000)`; proportional value if that ceiling is <=0. 64k gives 32,536; 32k gives 27,852 | [source]; worked values [computed] |
| Goose | 0.8 of the window (`GOOSE_AUTO_COMPACT_THRESHOLD`) | [source] |
| Cline | Trigger ratio 0.9, target 0.7, keep 20,000; if only a window is known, usable input is 0.9 of it | [source: constants; full flow not traced]. Docs page gives no number |
| Aider | No whole-session trigger: summarises history above `min(max(input/16, 1024), 8192)` tokens; repo map 1k tokens | [source], [docs] |

Our 57,344 is 87.5% of 64k and 24,000 is 73% of 32k. Small windows need a lower percentage because the reserve is roughly fixed.

## 4. llama.cpp server and Lemonade

### 4.1 Slots and the pool [source]
- Without `--kv-unified`: slot = `-c` / `--parallel` (65,536 / 4 = 16,384).
- With it: **every slot advertises the full `-c`, but all slots share one pool of that size.** Two active 43k sessions do not fit in 65,536.
- Slot size is also capped: "by the training context of the model". So Qwen3-4B at `-c 65536` gets at most its GGUF training length (HF config: 40,960) per slot.
- `--kv-unified-per-slot N` caps each slot: with `-c 131072`, two 64k sessions always fit.
- **Lemonade pins `--parallel 1` by default**, because unified KV "advertises the full ctx_size to every slot instead of dividing it." Our `--parallel 4` overrides that safeguard.

### 4.2 Two different overflow errors [source]
1. **One prompt too big**: HTTP 400, rejected before any work:
   `{"error":{"code":400,"type":"exceed_context_size_error","message":"request (N tokens) exceeds the available context size (M tokens), try increasing it","n_prompt_tokens":N,"n_ctx":M}}`
2. **Shared pool exhausted mid-decode**: "Context size has been exceeded." Plain server error, no token fields, and **every active slot is failed and cleared**, after idle slots are cleared and smaller batches tried. OpenCode does not see it as overflow. `--parallel 2` plus a per-slot cap prevents it.

Lemonade rewrites case 1: `type: "invalid_request_error"`, `code: "context_length_exceeded"`, original under `details.response` (so `n_prompt_tokens` and `n_ctx` should sit at `error.details.response.error.*`). OpenCode recognises that code. Case 2 does not match Lemonade's patterns. Streaming requests were not traced.

### 4.3 Lemonade `ctx_size` [docs]
- Set globally, per load, or saved per model. On a chat request it is "Ignored when the model is already loaded."
- `-1` sizes automatically. With `--n-cpu-moe` its code classes the model as not fully offloaded; that estimate path was not traced, so set the size explicitly.
- `GET /v1/models` gives `context_length` (the loaded `ctx_size` while running); the options endpoint gives `resolved_ctx_size`. The router should read these rather than hard-code a window.
- Lemonade proxies `/tokenize`.

### 4.4 Cache reuse on our models: the largest risk
- **`--cache-reuse` and `--context-shift` cannot work on Qwen4** [source]: both need a shiftable KV, and Qwen4's multi-section RoPE makes `get_can_shift()` false. Both are off by default anyway.
- Qwen4 is hybrid: 30 of 40 layers hold a recurrent state that cannot be rewound. A changed prefix restarts from a saved checkpoint, or from zero. Defaults: 32 checkpoints per slot, 8,192 tokens apart.
- **Upstream bug still open** [source: GitHub]: issue #24055 "Context checkpoints always invalidated on hybrid/recurrent models"; fix PR #25592 open, updated 2026-12-05. A reporter there, via a blog [blog, Nov 2026], measured a 38,500-token prompt at 40.8 s full against 0.1-0.3 s restored. b12973 has some hybrid handling in its slot code, so **whether we are hit must be measured.**
- `--cache-ram` (default 8,192 MiB) keeps idle prompts in RAM. With unified KV, idle slots are saved there and **cleared from VRAM whenever a new task starts**; keep it on. With 62 GB RAM, 16384 is reasonable [judgment].
- Cached and uncached runs can differ: a 2026 paper found cache-induced divergence rising from 37.4% of episodes at 16-bit to 82.5% at 4-bit weights (Qwen2.5-7B), with no detectable net accuracy change.
- Slot save/restore exists (`--slot-save-path`); not needed while `--cache-ram` works.

### 4.5 Prompt speed
- CUDA copies CPU-resident weights to the GPU for batches of 32 or more tokens [source]. That copy is paid per physical batch, so a larger `-ub` spreads it.
- Guidance **disagrees**: a Hugging Face community guide [blog, Jan 2026] recommends `-b 4096 -ub 4096` for CPU-offloaded MoE; an Arc B60 test of a 35B-A3B [blog, May 2026] gained 25-30% at `-ub 2048` but collapsed at 4096 (377 to 195 tok/s). Different GPU and backend. **Start at `-b 2048 -ub 2048`.**
- Fewer CPU layers should help most. For scale, Unsloth reports 6,000-7,700 tok/s prompt speed with experts on a B200 [docs]; not a target for us.
- Sources disagree which end `--n-cpu-moe N` offloads: the README says "the first N layers", the guide says highest-numbered first.

### 4.6 KV quantization
- localbench [blog, Apr 2026]: Qwen 3.6 at q8_0 stayed under KL 0.04 overall, but **long documents were worst at 0.142**. One blog, not our model.
- Since KV is cheap here, f16 costs only about 0.7 GiB more at 64k. **If quality looks off, try f16 before shrinking context.** For the dense 4B, q8_0 saves 4.2 GiB at 64k: keep it.
- No solid speed numbers were found. The draft context has its own types (`-ctkd/-ctvd`, default f16).

### 4.7 Counting tokens
- `POST /tokenize` with `content` returns `tokens`. It counts raw text, so the chat template and tool schemas must be rendered first.
- After a call, `usage.prompt_tokens` and `usage.prompt_tokens_details.cached_tokens`; or `timings`: context used = `prompt_n + cache_n + predicted_n` [docs].

## 5. KV memory math [computed]

```
bytes/token = attention_layers x kv_heads x head_dim x 2 (K+V) x bytes_per_element
f16 = 2.0    q8_0 = 34/32 = 1.0625    q4_0 = 18/32 = 0.5625
```
Hybrid: count only full-attention layers. The recurrent state is per slot, not per token.

**Qwen4-35B-A3B**: 10 full-attention layers x 2 KV heads x 256 x 2 = 10,240 elements, plus a QSA indexer cache in llama.cpp (raw and pooled key, 2 x 128, 10 layers) = 2,560. Total 12,800. The MTP draft layer adds 1,280 (f16 by default).

| Context | Qwen4 q8_0 + MTP f16 (16,160 B/tok) | Qwen4 all f16 (28,160 B/tok) | Qwen3-4B q8_0 (78,336 B/tok) | Qwen3-4B f16 (147,456 B/tok) |
|---|---|---|---|---|
| 16,384 | 0.25 GiB | 0.43 | 1.20 | 2.25 |
| 32,768 | 0.49 | 0.86 | 2.39 | 4.50 |
| 65,536 | **0.99** | 1.72 | **4.78** | **9.00** |
| 131,072 | **1.97** | 3.44 | 9.56 | 18.0 |
| 262,144 | 3.95 | 6.88 | n/a | n/a |

Qwen3-4B: 36 layers x 8 x 128 x 2 = 73,728 elements.

- **128k fits in 24 GB easily for the coder: about 2 GiB.** The real VRAM users are MoE weights (about 20 GB at Q4_K_M per Unsloth) and the small model's KV.
- **The 4B router's 64k context costs 5 to 9 times the 35B's.** Cutting it to 16k frees about 3.6 GiB (q8_0) or 6.75 GiB (f16). At roughly 0.5 GiB of experts per layer (20.4 GB / 40), that is about 7 or 13 more layers on the GPU.
- Not included: compute buffers (grow with `-ub`), recurrent state (about 2 MiB x 30 layers per slot, times MTP rollback snapshots), checkpoints in RAM. Read the server's load log for real sizes.
- Choosing a context: `ctx = (free VRAM - 1 GiB - compute buffers) / bytes_per_token`. Lemonade reserves 1 GiB headroom plus 5% of weights (0.5-1.75 GiB) and 0.25 GiB for speculation on a discrete GPU [source].

## 6. Cutting what fills the context

| Technique | Measured effect | Source |
|---|---|---|
| Load tools on demand | 77K to 8.7K tokens; "85% reduction"; Opus 4 tool accuracy 49% to 74%. Suggested when definitions exceed 10K tokens | Anthropic, Nov 2025 [blog, vendor-run] |
| Claude Code's default | MCP tools deferred by default; optional mode defers at 10% of the window | [docs] |
| Clear old tool results | With context editing: +29%; -84% tokens over 100 turns. Vendor-run, web search | Anthropic [blog] |
| Mask old observations | "halves cost" while matching LLM summarisation, SWE-bench Verified | Complexity Trap [paper, 2025] |
| Cap tool output | Claude Code: 25,000 tokens for MCP and reads, 30,000 characters for shell. Too large for a 64k window | [docs] |
| Sub-agents | Return "often 1,000-2,000 tokens". Cost: multi-agent used about 15x chat tokens | Anthropic [blog] |
| Whole files over chunks | At equal budget, exact-file selection resolved 9.3-12.7 points more issues than the best retriever | Skip the Compressor [paper, 2026] |
| Stable prefix | "KV-cache hit rate is the single most important metric"; input:output about 100:1; "even a single-token difference can invalidate the cache" | Manus, Jul 2025 [blog] |

What to do here:
1. **Cut the first turn first.** At 300 tok/s, 31.6k to 12k saves about 65 s per cold start and returns 19.6k of working room. No deferred tool loading was found in OpenCode 1.19.6's MCP, tool or session source, so disable MCP servers globally (`"tools": {"name*": false}`) and enable them per agent. A local equivalent is one `search_tools`/`call_tool` MCP proxy [judgment].
2. **Keep the prefix fixed.** Sort tools, no per-turn timestamps, no per-turn retrieval in the system prompt; put RAG results in the last user message. OpenCode's system prompt includes the date (changes daily) **and the model ID**.
3. **RAG picks files; then show the exact lines.** Do not send compressed code to be edited.
4. **Sub-agents on one GPU are serial and cold.** Use them for wide searches with large output, not small lookups.
5. Masking conflicts with caching: on a hybrid model, editing old messages forces reprocessing. Cap output at creation instead, and leave `prune` off.

## 7. What the per-turn router should watch

| Signal | Source | Action |
|---|---|---|
| Real tokens | last turn's `usage.total_tokens` + `/tokenize` of the new text only | Never refuse on chars/3. It gave 70k for 43k real: 63% high, about 4.9 chars per real token |
| Window | Lemonade `context_length` | Refuse only if measured tokens + output reserve exceed it; otherwise let the server decide |
| Refusal format | HTTP 400, `error.code: "context_length_exceeded"` | Makes OpenCode compact instead of failing |
| Compaction pressure | tokens / window | Log at 70%; the client compacts at about 87% |
| Cold cost | (tokens - `cached_tokens`) / measured tok/s | If over 30 s, do not switch model |
| Cache health | `cache_n` against the last prompt size | If under 50% with an unchanged prefix, log a cache miss |
| Pool | sum of active slots against `-c` | Queue rather than exhaust the pool |
| VRAM/RAM | free VRAM, free RAM | Do not load a second model below 1 GiB free VRAM |

**Pin the model per session.** Switching loses the prefix: at 43k tokens and 300 tok/s a return to a cold coder costs up to 143 s. OpenCode also writes the model ID into the system prompt, so if the client sees the change the prefix differs near its start. Choose at session start; send side jobs (titles, classification, sub-agents) to the small model as separate requests; switch at a compaction, when the cache is lost anyway. This is [judgment]: **no authoritative source was found on per-turn routing for local models.** Nearest support: Manus on prefix stability, and Qwen Code's docs, which say the main model keeps compression "eligible to share the main session's prompt cache".

**Summary model:** use the coder, not the 4B. A 57k transcript does not fit the 4B's 32k.

## 8. Disagreements
- **Safe length:** NoLiMa/RULER (2024-25) warn at 32K; Qwen's 2026 table shows little loss to 256K.
- **Minimum length:** Qwen3.6's card wants 128K or more; we recommend 64k on latency.
- **Compaction point:** 73-95% of the window across tools; one 2026 paper found threshold mattered for only one of the models it could assess.
- **`-ub`:** 4096 (guide) against 2048 (Arc test).
- **Masking against caching:** Anthropic and JetBrains favour clearing old results; Manus says append-only. For local hybrid models, caching wins.
- **Retrieval:** Anthropic favours just-in-time reads; the CQ2-CARE paper favours choosing whole files up front. Both reject dumping everything.

## 9. Gaps
- No independent long-context or agentic test of Qwen4-35B-A3B at Q4.
- No source on compaction thresholds below 100K.
- No CUDA `-ub`/`--n-cpu-moe` sweep for an A5000.
- Not verified: our Lemonade version, the Macs' Lemonade app defaults, Metal prompt speed, Lemonade's streaming overflow error, recurrent-state size, why `--n-cpu-moe` is 36.
- A DeepSeek V4 Flash KV-quantization post appeared in search but returned 404, so it is not used.

## 10. Provenance (all accessed 2026-12-10)

| URL | Type, date | Supports |
|---|---|---|
| https://huggingface.co/Qwen/Qwen4-35B-A3B (README, config.json) | card, Dec 2026 | Native context, output advice, KV inputs |
| https://huggingface.co/Qwen/Qwen3.6-35B-A3B | card | 128K minimum advice |
| https://huggingface.co/Qwen/Qwen3-4B (README, config.json) | card | 32,768 native, YaRN caveats, KV inputs |
| https://huggingface.co/Qwen/Qwen3-Embedding-4B | card | 32k context |
| https://arxiv.org/html/2608.30320 | paper, Aug 2026 | QSA RULER/MRCR table |
| https://unsloth.ai/docs/models/qwen4 | docs, Dec 2026 | Quant sizes, RAM tiers, B200 speed |
| https://arxiv.org/abs/2502.05167 | paper, 2025 | NoLiMa |
| https://arxiv.org/abs/2404.06654 | paper, 2024 | RULER |
| https://arxiv.org/abs/2505.07897 | paper, 2025 | LongCodeBench |
| https://arxiv.org/abs/2307.03172 | paper, 2023 | Lost in the Middle |
| https://www.trychroma.com/research/context-rot | vendor report, 2025 | Context rot |
| https://arxiv.org/html/2610.31778 | paper, Nov 2026 (v2) | Compaction thresholds in OpenCode |
| https://arxiv.org/abs/2508.21433 | paper, 2025 (v3) | Observation masking |
| https://arxiv.org/abs/2610.21073 | paper, 2026 | Whole files against retrieval |
| https://arxiv.org/abs/2609.04748 | paper, Nov 2026 (v3) | Cache-induced divergence |
| https://github.com/anomalyco/opencode/tree/v1.19.6 (`session/overflow.ts`, `session/compaction.ts`, `session/system.ts`, `tool/truncate.ts`, `tool/read.ts`, `provider/transform.ts`, `provider/error.ts`, `llm/src/provider-error.ts`; docs `config.mdx`, `providers.mdx`, `mcp-servers.mdx`) | source and docs | Section 3.1, MCP disabling |
| https://github.com/ggml-org/llama.cpp/tree/b12973 (`tools/server/*`, `src/models/qwen4exp.cpp`, `src/llama-kv-cache.cpp`, `src/llama-memory-hybrid-idx.cpp`, `src/llama-context.cpp`, `ggml-cuda.cu`) | source and docs | Sections 4.1, 4.2, 4.4, 4.5, 4.7, 5 |
| https://github.com/ggml-org/llama.cpp/issues/24055 | issue, open | Hybrid checkpoint bug |
| https://github.com/ggml-org/llama.cpp/pull/25592 | PR, open, 2026-12-05 | Proposed fix |
| https://github.com/ggml-org/llama.cpp/pull/16391 | PR, merged 2025-10 | `--cache-ram` design |
| https://www.vincentschmalbach.com/why-llamacpp-reprocesses-the-whole-prompt-after-every-tool-call-and-how-to-keep-the-kv-cache-warm/ | blog, 2026-11-10 | Reported reprocessing times |
| https://huggingface.co/blog/Doctor-Shotgun/llamacpp-moe-offload-guide | blog, 2026-01-30 | `-ub` for offloaded MoE |
| https://sanmai.github.io/slop/2026/05/08/llama-cpp-batch-size-arc-b60.html | blog, 2026-05-08 | `-ub` sweep on Arc |
| https://localbench.substack.com/p/kv-cache-quantization-benchmark | blog, 2026-04-24 | KV quantization KL |
| https://github.com/lemonade-sdk/lemonade (main `ae63fd8a`: `wrapped_server.cpp`, `llamacpp_server.cpp`, `auto_context_budget.h`, `docs/api/openai.md`, `docs/api/llamacpp.md`) | source and docs | Section 4.3, error rewrite, `--parallel 1` |
| https://code.claude.com/docs/en/model-config.md, env-vars.md | docs | Claude Code thresholds, output caps, tool search |
| https://github.com/openai/codex (`codex-rs/protocol/src/openai_models.rs`) | source, main | Codex 90%/95% |
| https://github.com/QwenLM/qwen-code (`chatCompressionService.ts`, settings.md) | source and docs, main | Qwen Code thresholds |
| https://github.com/block/goose (`oi-kit-context-management/src/lib.rs`) | source, main | Goose 0.8 |
| https://github.com/cline/cline (`compaction-shared.ts`), https://docs.cline.bot/features/auto-compact.md | source and docs, main | Cline ratios |
| https://github.com/Aider-AI/aider (`aider/models.py`), https://aider.chat/docs/repomap.html | source and docs | Aider limits |
| https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents | vendor blog, 2025-09-29 | Compaction, sub-agent summaries |
| https://www.anthropic.com/engineering/advanced-tool-use | vendor blog, 2025-11-24 | Tool search numbers |
| https://www.anthropic.com/engineering/writing-tools-for-agents | vendor blog, 2025 | 25,000-token tool cap |
| https://www.anthropic.com/engineering/multi-agent-research-system | vendor blog, 2025 | 15x tokens |
| https://www.anthropic.com/news/context-management | vendor blog, 2025 | +29%, -84% |
| https://manus.im/blog/Context-Engineering-for-AI-Agents-Lessons-from-Building-Manus | blog, 2025-07-18 | Cache-hit priority, 100:1 |
