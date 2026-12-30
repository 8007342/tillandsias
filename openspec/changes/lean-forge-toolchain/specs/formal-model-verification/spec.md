## ADDED Requirements

### Requirement: the forge Lean sibling is the recorded runtime exception

The operator decision of 2026-12-19 ("Yes, we want to add lean capabilities
to the forges. Please update forges and allowlists on networks and wherever
needed to give agents running in forges access to LEAN facilities.") SHALL be
the recorded operator decision that admits Lean to the user runtime, with the
justification that the user asked for a proof project. The admission SHALL be
limited to the opt-in `images/lean/` sibling, the forge's `lean` front and its
MCP registration, the toolchain wiring in the headless crate, and the proxy
hosts it needs. The runtime-boundary check SHALL keep refusing a Lean, elan or
lake reference in any other runtime image path, and SHALL keep refusing Lean
in the forge image's own layers.

@trace spec:formal-model-verification, order:2959-c7x8, order:1550-n4eb

#### Scenario: the sibling is admitted

- **WHEN** the runtime-boundary check reads `images/lean/Containerfile`
- **THEN** it passes and cites this decision

#### Scenario: Lean in the forge image is still refused

- **WHEN** `images/default/Containerfile.base` gains a step that installs elan
- **THEN** the runtime-boundary check fails and names the path
