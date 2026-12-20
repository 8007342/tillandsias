# Proposal: a project declares its own agent roles

@trace order:2995-rs36

Status: **design only. Nothing is built.** The operator reviews the wording an agent or user would read
(design.md, section 8) and the open questions (section 9) before any row is filed from tasks.md.

## Why

A project can split its work between small, focused agents. The Lean project does: a planner, many provers, a critic, a
librarian (8007342/lean, `openspec/changes/lean-local-experts-runtime/design.md`, section 15.2). It describes a role as
a prompt, a tool list, a budget and a model tier, and "not a service to keep running".

Today a project has no single place to declare one. Each harness has its own format, folder and field names, and the
local-model agents in a forge are fixed in the image. A project that wants the same prover under Claude Code and
OpenCode has to write it twice and keep both in step.

## What changes

1. One file in the project, `.tillandsias/agent-roles.yaml`, declares up to 12 roles.
2. When a forge starts, each role is translated into the format of the harness that runs there. The generated files stay
   in the forge's home folder and never appear in the project's checkout.
3. A role can only narrow. It never gets a tool, a network host, a credential or a permission that its lane lacks.
4. A role that cannot be honoured on a harness is left out, and the launch says which role and why. It is never started
   with a wider tool list or on another tier.
5. `tillandsias-plan roles check` validates the file and shows, for each harness, which limits are enforced and which
   are only written in the prompt.

## What does not change

- Harness-native agent files in a project keep working, untouched.
- The call-graph rule FORGE-ROUTER-3 stands: a local agent never calls a cloud agent.
- A role starts nothing by itself. An agent or a person starts it, as with any sub-agent today.
- Tool permission prompts, the egress proxy and credential isolation are untouched.

## Out of scope

- Scheduling, queues and long-running role processes.
- Sharing roles between projects.
- A telemetry collector. Roles only give it a name to record.
