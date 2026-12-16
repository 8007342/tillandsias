<!-- tillandsias:local-experts:begin (order 2886-j7yf; seeded by the forge, edits here are replaced at launch) -->
## Local Experts: ask them first

This forge runs Local Experts on this host. They are the fastest way to build
context. Call them through the `forge-plan` MCP server before you grep or read
whole files:

- `mcp__forge-plan__experts_retrieve`: cited excerpts for one standalone
  question naming the file, function, spec or rule. Trust only hits with
  `above_floor: true`, and read the cited span before acting on it.
- `mcp__forge-plan__spec_answer`: one spec requirement, answered with citations.
- `mcp__forge-plan__methodology_ask`: one project rule or workflow question.
- `mcp__forge-plan__expert_capability`: call once at the start to see which
  answers this session can give.

On `unsupported:` or `not-ready:`, say so and fall back to reading the files.
Never guess. `not-ready:` carries `retry_after_s`.
<!-- tillandsias:local-experts:end -->
