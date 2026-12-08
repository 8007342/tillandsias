## MODIFIED Requirements
### Requirement: On-demand MCP server startup
(add) Servers SHALL also defer *schemas*: at startup only `tools_index` is listed,
and `tool_schema(name)` returns a full schema on first use (METER-4).
