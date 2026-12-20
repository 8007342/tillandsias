# Design: project agent roles

@trace order:2995-rs36

## 1. What each harness offers today

Read from the official documentation on 2026-12-20. "Not documented" means the pages I read do not say.

| Harness | User-level folder | Tool limit | Model | Turn limit |
|---|---|---|---|---|
| Claude Code | `~/.claude/agents/<name>.md` | `tools`, `disallowedTools` | `model` | `maxTurns` |
| OpenCode | `~/.config/opencode/agents/<name>.md`, or the config file | per-agent permissions | `model` | `steps` |
| Codex | `~/.codex/agents/<name>.toml` | no allowlist documented | `model` | not documented |
| Copilot | not documented on the page read | `tools` | `model` | not documented |
| Antigravity | not documented | not documented | not documented | not documented |

Sources: code.claude.com/docs/en/sub-agents, opencode.ai/docs/agents, learn.chatgpt.com/docs/agent-configuration/subagents,
docs.github.com/en/copilot/reference/custom-agents-configuration.

Two facts shape the design:

- **No harness documents a time or token limit for a sub-agent.** Only turns can be enforced, and only on two of them.
- **The OpenCode page describes newer field names** than the forge's pinned 1.19.6 config uses (`permission.task`,
  `tools`). The first implementation task is to test the fields on the pinned version.

## 2. The file

`.tillandsias/agent-roles.yaml`, next to `branch-discipline.yaml` and `command-policies.yaml`:

```yaml
version: 1
roles:
  - name: prover
    purpose: "Proves one lemma and reports the blocker when it cannot."
    prompt_file: agents/prover.md
    tier: cloud-small
    tools: [read, search, edit, shell, "mcp:lean"]
    budget: { turns: 8 }
    may_call: [lemma-finder]
  - name: lemma-finder
    purpose: "Finds existing lemmas for one question."
    prompt: "Return names and the signatures Lean printed. Never guess a name."
    tier: local-small
    tools: [read, search, experts]
    budget: { turns: 4 }
```

| Field | Rule |
|---|---|
| `name` | `[a-z][a-z0-9-]{1,31}`, unique |
| `purpose` | One line, at most 200 characters. The calling agent chooses a role by it |
| `prompt` or `prompt_file` | Exactly one. The file is inside the project and not behind a symlink that leaves it. At most 8 KiB |
| `tier` | One of the four in section 4 |
| `tools` | Required. One or more names from section 3. There is no "all" |
| `budget.turns` | Required, 1 to 100 |
| `may_call` | Optional, names from the same file. Empty when absent |

An unknown field is an error. That is what keeps `permissionMode`, `hooks`, `mcpServers` or a credential name out: they
are not ignored, they are refused by name.

## 3. Tools

A small neutral vocabulary, translated for each harness:

| Name | Gives |
|---|---|
| `read` | Read files in the project |
| `search` | Search names and text |
| `edit` | Change files |
| `shell` | Run commands, under the lane's command policy |
| `web` | Fetch pages, through the lane's proxy |
| `experts` | The Local Experts tools |
| `messages` | `msg_send`, `msg_recv`, `msg_list`, `msg_status` |
| `mcp:<server>` | Every tool of a server that the lane already runs |

`shell` can do most of what the others do, so a role that has it is not a read-only role. `roles check` says so.

## 4. Tiers

| Tier | Runs on |
|---|---|
| `local-small` | The host's DELEGATE role in `local-models-roles.json` |
| `local-large` | The host's CODE role |
| `cloud-small` | The harness's small cloud model |
| `cloud-large` | The harness's large cloud model |

- The mapping is data in the image, so a new model needs no change in any project.
- **A tier is a promise about where text goes.** A `local-*` role never runs in the cloud. When the host has no such
  model, the role is unavailable.
- A lane that runs only local models has no `cloud-*` roles.

## 5. Only ever narrower

A project file is written by whoever can push to the project, so it is treated like `AGENTS.md`: text an agent may
follow, with no power of its own.

- The effective tools are the declared ones that the lane already has.
- A role cannot add an MCP server, a network host, a mount, a credential, a hook or a permission mode.
- `may_call` cannot point from a `local-*` role to a `cloud-*` role (FORGE-ROUTER-3), and the graph has no cycles.
- A role's output is information for its caller. It approves nothing.

## 6. Translation

`tillandsias-plan roles render --harness <name>` is a pure function from the file and the lane's facts to generated
text. The entrypoint writes the result to the harness's user-level folder in the forge, so `git status` in the project
stays clean.

- **Claude Code**: one Markdown file per role. `maxTurns` from the budget, `tools` from section 3.
- **OpenCode**: entries in the generated config. Their names begin with `lemon-` for local and `cloud-` for cloud tiers,
  so the existing `permission.task` rules apply to them unchanged.
- **Codex, Copilot, Antigravity**: no role is written until a test shows that the harness enforces a tool limit. The
  launch notes that roles are not available there.
- **Same name as a native agent of the project**: the project's own native file wins and the role is left out, with a
  note. Claude Code documents that order; for OpenCode the translation applies it.

Found while writing the renderer (3001-bef6):

- **`may_call` does nothing on Claude Code.** Its documentation says that the list in `Agent(...)` is ignored inside a
  sub-agent, so the entry would let a role start any agent. A role never gets `Agent` there; the main agent calls both.
- **`local-*` roles are left out on Claude Code.** Its models all run in the cloud.
- **The lane's facts are one JSON file**: `tools`, `models` by tier, and `native_agents`, which names the image's own
  agents too, because a role called `coder` would otherwise replace `lemon-coder`. On OpenCode a local tier must name a
  `lemonade-router/` model and a cloud tier must not; anything else is refused.
- **OpenCode's public pages describe a newer format.** The entries use the `permission` map of the forge's own config.
  Task 1 has to show that 1.19.6 honours it, `steps` included.

Found while wiring the entrypoints (3001-mpym):

- **The flag is `TILLANDSIAS_AGENT_ROLES`**, read on the host. Only when it is `1`, `on` or `true` does the forge get it,
  and only then does `agent_roles_install` (images/default/lib-common.sh) run. It writes nothing without a
  `.tillandsias/agent-roles.yaml`. On Windows the variable has to reach the headless service in the VM; that is not done.
- **The facts are read, never chosen.** The tools are the harness's own plus the MCP servers its config runs; `experts`
  and `messages` come with forge-plan. The local tiers are the models of the image's `lemon-delegate` and
  `lemon-coder`.
- **No cloud tier has a model yet.** Section 4 says "the harness's small and large cloud model" and names none, so every
  cloud role is left out with `no-cloud-model`. On Claude Code that is every role. Naming those models is the
  operator's decision.

Roles cost context. Each adds its name and purpose to the caller's first turn. On the slim local tiers they are the
first thing dropped when the measured first turn is over budget, before any existing tool.

## 7. Budgets, honestly

`roles check` prints one row for each role and harness:

| Word | Meaning |
|---|---|
| `enforced` | The harness stops the role at this limit |
| `prompt-only` | The limit is written in the role's prompt and nothing stops the role |
| `unavailable` | The role is not offered there, with the reason |

Minutes and tokens are not fields in version 1, because no harness can enforce them. A field that looks like a limit and
is not one would be worse than none.

## 8. Wording

All text here that an agent or user would read:

1. Launch note, role left out: `note:agent-role:<name>:unavailable:<reason>`. The reasons are `no-local-model`,
   `no-cloud-model`, `tool-not-in-lane:<tool>`, `native-agent-has-this-name` and `harness-has-no-tool-limit`.
2. Launch note, file refused: `refused:agent-roles:<field>:<cause>`. The forge still starts, without roles.
3. Last line added to every role's prompt: "Stop after <n> turns. If you are not done, report what is missing."
4. `roles check` help: "Check .tillandsias/agent-roles.yaml and show which limits each harness enforces."

The `purpose` and the prompt are the project's own words.

## 9. The operator's answers

The coordinator (macuahuitl-fedora) reported on 2026-12-20 that the operator approved section 8 as written and answered
the three questions of this section:

1. A role may use a cloud tier without asking. The lane could already start a cloud sub-agent, and the turn limit makes
   a role cheaper than that.
2. A role is left out when one of its tools is missing. A prover without its checker would guess.
3. 12 roles is enough. The Lean project lists nine, of which seven use a model.

## 10. Alternatives not chosen

- **Copy native files for each harness into the project.** It works today, needs writing twice, and gives every role
  whatever power its native format allows.
- **One role server that starts agents itself.** It would need its own credentials and lifecycle. The harnesses already
  start sub-agents.
