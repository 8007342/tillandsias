# Reading rule, written before any measurement (order 2942-qiap, yoga, 2026-12-17)

Question: does the model emit VALID and CORRECT OpenAI tool calls through Lemonade?
Tools: tools.json (experts_retrieve, read_file, grep). Cases: cases.tsv, 15 that need a
tool and 5 that need none. One request per case, temperature 0, max_tokens 256,
tool_choice "auto", a fixed system line: "You are a coding agent in a repository. Use a
tool when it helps; answer directly otherwise."

A tool case is RIGHT when the reply's first tool call names the expected tool, its
arguments parse as a JSON object, every required parameter is present, and the
expected argument contains the expected text (case-insensitive).
A no-tool case is RIGHT when the reply has no tool call.

A model PASSES when at least 18 of 20 cases are right (90%), AND no tool call has
arguments that fail to parse. Set here by yoga; not a fleet floor.
Models: Qwen3-4B-Instruct-2507-GGUF on the GPU (reference), qwen3.5-2b-FLM and
qwen3-it-4b-FLM on the NPU (think off for qwen3.5). One run each.
