## ADDED Requirements

### Requirement: METER-1 — Metrics are defined
| metric | unit | definition |
|---|---|---|
| tool_schema_chars{harness,lane} | chars | bytes of tools/list JSON sent on turn 1 |
| first_turn_tokens{harness,lane} | tokens | (msg chars + schema chars)/3 + 2048 |
| first_turn_ctx_pct{lane} | % | first_turn_tokens / chat_ctx_size |
| expert_answer_tokens | tokens | excerpt payload returned per retrieve |
| cites_used | count | cites in the answer that the caller referenced (delegate ids or feedback) |
| refusal_rate | % | REFUSE / retrieves, split present/absent (harness) |
| retrieve_latency_ms | p50/p95 | expert-serve receive to response, warm only |
| warm_hit_rate | % | requests served with no LOADING transition |
| evictions{role,reason} | count | WARM->COLD transitions |
| delegate_tokens_in/out | tokens | per /v1/delegate call |

### Requirement: METER-2 — Emission only through curated tray events
Metric lines SHALL go from the router and expert-serve to the tray's metrics socket.
The tray SHALL publish only the curated events ctx.first_turn, experts.answer,
delegate.result, warmth.transition, warmth.evict and metrics.digest.

### Requirement: METER-3 — Budgets are data and are enforced
Budgets per profile SHALL live in `images/default/context-budgets.lua`. The litmus
`litmus-context-budget` SHALL fail when the measured schema chars or first-turn
tokens of any lane exceed its budget, or when a commit raises a budget without an
`Operator-Approved-Budget:` trailer.

### Requirement: METER-4 — Progressive disclosure
MCP servers SHALL expose `tools_index` and `tool_schema(name)`. Harnesses that
support it SHALL load schemas on demand. The others SHALL receive the per-lane
pinned core set.
