# project-agent-roles delta

@trace order:2995-rs36

## ADDED Requirements

### Requirement: A project declares agent roles in one file

A project MAY declare up to 12 agent roles in `.tillandsias/agent-roles.yaml`. Each role MUST have a unique `name`, a
`purpose`, exactly one of `prompt` and `prompt_file`, a `tier`, a non-empty `tools` list and `budget.turns`. The file
MUST be refused as a whole when a field is unknown, missing or out of bounds, when `prompt_file` resolves outside the
project, or when `may_call` names an unknown role or forms a cycle. The refusal MUST name the field and the cause. A
refused or absent file MUST NOT stop the forge from starting.

#### Scenario: An unknown field is refused by name
- **WHEN** a role carries `permissionMode: bypassPermissions`
- **THEN** no role of the file is offered
- **AND** the launch note names `permissionMode`
- **AND** the forge starts

#### Scenario: A prompt outside the project is refused
- **WHEN** `prompt_file` resolves, through a symlink, to a path outside the project
- **THEN** the file is refused and the note names `prompt_file`

### Requirement: A role never has more power than its lane

A role's effective tools MUST be a subset of the tools its lane already has. A role MUST NOT add an MCP server, a
network host, a mount, a credential, a hook or a permission mode. When the lane lacks a declared tool, the role MUST be
left out and MUST NOT start with another tool list.

#### Scenario: A missing tool leaves the role out
- **WHEN** a role declares `mcp:lean` in a lane that runs no Lean server
- **THEN** the role is not offered
- **AND** the launch note names the role and the tool

### Requirement: A local role stays local

A role with a `local-*` tier MUST run on a model served by the host or the forge. When there is no such model the role
MUST be left out. It MUST NOT run in the cloud instead. A `local-*` role MUST NOT be able to call a `cloud-*` role.

#### Scenario: No local model
- **WHEN** a `local-small` role is declared on a host that serves no local model
- **THEN** the role is not offered and no cloud request is made for it

#### Scenario: A local role names a cloud role
- **WHEN** `may_call` of a `local-small` role names a `cloud-large` role
- **THEN** the file is refused and the note names `may_call`

### Requirement: Roles are translated for the harness and leave the checkout clean

When a forge starts, the valid roles MUST be written in the running harness's own format, outside the project's
checkout. Where the harness can limit turns, `budget.turns` MUST set that limit. A harness with no tested tool limit
MUST be offered no roles. A native agent of the project with the same name MUST win over the role.

#### Scenario: The checkout stays clean
- **WHEN** a forge starts in a project that declares roles
- **THEN** `git status` in the checkout shows no new file

#### Scenario: The turn limit reaches the harness
- **WHEN** a role with `budget.turns: 8` is translated for Claude Code
- **THEN** its generated file carries `maxTurns: 8`

### Requirement: The check says which limits are real

`tillandsias-plan roles check` MUST validate the file without starting an agent. For each role and harness it MUST
report each limit as `enforced`, `prompt-only` or `unavailable`, the last with its reason. It MUST NOT report
`enforced` for a limit that no test has shown to hold on the pinned harness version.

#### Scenario: A limit that nothing enforces
- **WHEN** a role is checked for a harness with no turn limit
- **THEN** its budget is reported as `prompt-only` or the role as `unavailable`, never as `enforced`
