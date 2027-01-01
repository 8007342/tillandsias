# Tool-call validity on yoga, 2026-12-17 (order 2942-qiap)

Read against READING-RULE.md, committed before any measurement (fc71d280f).
Lemonade 2026.50.5 in the inference image from work/2936-rsgq, one run per
model at temperature 0 (`toolcalls.sh`). Times are the whole call, up to 256
tokens.

| model | device | right | unparseable arguments | call p90 | verdict |
|---|---|---|---|---|---|
| Qwen3-4B-Instruct-2507-GGUF (reference) | GPU, Vulkan | 20/20 | 0 | 2.73 s | passes |
| qwen3.5-2b-FLM (think off) | NPU | 16/20 | 0 | 2.00 s | **FAILS** (needs 18) |
| qwen3-it-4b-FLM | NPU | 18/20 | 0 | 3.46 s | passes, at the bar |

## Misses

- qwen3.5-2b calls experts_retrieve when no tool is needed: n02 (thank you in
  French), n04 (a haiku), n05 (is Rust compiled). It also used it for t12
  ("where is fn main defined"), which needs grep. Every call it made was
  well-formed, but it over-uses the experts tool.
- qwen3-it-4b answered t07 in text ("I cannot read or access files directly")
  instead of calling read_file. For t12 it called grep with `fn\s+main`, a
  correct regex that the rule's plain substring "fn main" does not match. Under
  the rule this is a miss; a regex-aware check would count it right.

## What this means for linux-small-npu

- qwen3.5-2b should not run tool-using agent turns. Its place stays answer
  synthesis from excerpts handed to it, where the experts bench found it
  accurate and willing to decline.
- qwen3-it-4b on the NPU is usable for DELEGATE-style tool turns, at the bar and
  slower than the GPU 4B.
- On this host the GPU 4B is the stronger tool caller. The placement row decides.

Limits: 20 cases by one author, one run, three tools, single-turn only (no tool
results fed back).
