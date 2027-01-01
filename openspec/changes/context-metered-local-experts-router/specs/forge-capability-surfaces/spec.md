## ADDED Requirements

### Requirement: CAP-1 — The tray computes one capability record per host and forge
The tray SHALL compute the capability record as a pure function of host_profile.rs,
the accel capability probe document and live residency, and SHALL write it
read-only to `/run/tillandsias/capability.lua` in each forge and serve it as the MCP
resource `forge-plan://capability`. The record MUST NOT contain credentials or tokens.

#### Scenario: CPU-only host
- **WHEN** the tray runs on a host whose probe reports no usable GPU and an NPU
  without an engine
- **THEN** the record has profile `linux-cpu`, local_chat=false, local_fat=false,
  image_gen=false, experts.ready=true

### Requirement: CAP-2 — Nothing is offered that cannot run
Every harness MCP, agent and tool config and the AGENTS.md Local Experts block SHALL
be rendered from the capability record by one Lua renderer. A tool, MCP server, agent
or AGENTS.md line whose capability is false MUST NOT appear.

#### Scenario: no local Qwen on yoga
- **WHEN** a forge opens on a host with local_chat=false
- **THEN** no `lemonade-router` provider, `lemon-*` agent, `delegate_local` tool,
  image tool or AGENTS.md delegate line exists in any harness config

#### Scenario: capability changes at runtime
- **WHEN** the record changes (a model is quarantined or the IMAGE role is evicted
  permanently)
- **THEN** the renderer regenerates surfaces and the router refuses the now-absent
  role with `not-available`

### Requirement: CAP-3 — host-browser is index-only until used
host-browser SHALL appear at startup only as an index entry of at most 200 chars.
Its full schemas load on first use.
