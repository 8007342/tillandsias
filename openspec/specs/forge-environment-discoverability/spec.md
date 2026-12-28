# spec: forge-environment-discoverability

<!-- # freshness: auditor=linux-tlatoani-claude-20260807t021700z date=2026-08-07 verdict=updated scope=full re-read during 606-xu52/606-z389; added plan_next selector requirement+Test and the generic-project bootstrap quartet; retro-created Implementation Notes now outdated in part (the spec actively governs the EXPERTS surface) -->

## Status

active

## Overview

Define the runtime discovery interface for the forge container, allowing agents and developers to query the installed toolchains, available services, and available inference models. This spec keeps the forge self-documenting without assuming a richer command tree than the current scripts expose.

@trace spec:forge-environment-discoverability

## Requirements

### Requirement: Inventory CLI lists installed toolchains
<!-- req-id: 299f227e -->

The forge MUST provide a `tillandsias-inventory` command that outputs a structured list of all installed programming language toolchains and their versions.

#### Scenario: User queries installed languages
- **WHEN** a user runs `tillandsias-inventory` inside the forge
- **THEN** the command outputs a machine-readable list of installed toolchains with versions
- **AND** includes: Rust (+ cargo), Go, Python, Node.js, Java (Maven/Gradle), C/C++ (gcc/clang), Nix, etc.
- **AND** each entry includes the canonical version identifier (e.g., `rust: 1.75.0, rustc`)

#### Scenario: Verbose inventory with paths
- **WHEN** a user runs `tillandsias-inventory --json`
- **THEN** the output includes the path to each binary (e.g., `/usr/bin/rustc`, `/nix/store/.../python`)
- **AND** optional: last-updated date if applicable

### Requirement: Services CLI lists running containers and services
<!-- req-id: 9a2420a1 -->

The forge MUST provide a `tillandsias-services` command that queries the enclave network and lists running containers with their network endpoints and roles.

#### Scenario: Agent discovers services
- **WHEN** a user runs `tillandsias-services` inside the forge
- **THEN** the command outputs a list of containers accessible via the enclave network
- **AND** includes: proxy (HTTP/HTTPS caching), git-service (git daemon + push), inference (ollama REST API), etc.
- **AND** each entry includes network endpoint (host:port or unix socket)

#### Scenario: Service discovery for inference
- **WHEN** an agent runs `tillandsias-services --json`
- **THEN** the command outputs the ollama API endpoint (e.g., `http://inference:11434`)
- **AND** a list of available models (output from `ollama list`)

### Requirement: Models CLI queries available LLM models
<!-- req-id: 1292534a -->

The forge MUST provide a `tillandsias-models` command that queries the inference service and lists available language models with their capabilities.

#### Scenario: Agent discovers model inventory
- **WHEN** a user runs `tillandsias-models` inside the forge
- **THEN** the command outputs models accessible via the inference container
- **AND** includes: baked models (T0: qwen2.5:0.5b, T1: llama3.2:3b) and any lazy-pulled models
- **AND** each entry includes model name, size, tier classification

#### Scenario: Models CLI stays machine-readable
- **WHEN** a user runs `tillandsias-models --json`
- **THEN** the output is machine-readable JSON
- **AND** includes tier classification (T0 = instant, T1 = fast, T2-T5 = larger/slower)

### Requirement: Welcome banner on terminal entry
<!-- req-id: 8c30cad9 -->

The forge MUST display a welcome banner when a user opens an interactive terminal session. The banner SHOULD be brief and point to discovery commands.

#### Scenario: User enters maintenance terminal
- **WHEN** a user runs `tillandsias attach /path/to/project --terminal`
- **THEN** an interactive bash/zsh shell opens with a welcome banner
- **AND** the banner mentions key discovery commands: `tillandsias-inventory`, `tillandsias-services`, `tillandsias-models`
- **AND** the banner is non-intrusive (e.g., colorized, brief, not blocking)

### Requirement: Discovery commands are discoverable via `--help`
<!-- req-id: ad873245 -->

All discovery commands MUST support `--help` and provide usage examples.

#### Scenario: User discovers available commands
- **WHEN** a user runs `tillandsias-inventory --help`
- **THEN** the output includes the command purpose and `--json`
- **AND** includes example usage for the flat command shape

### Requirement: MCP host-services tool surface is organically discoverable
<!-- req-id: 22a60484 -->

The forge MUST expose host-service tools (preview.publish, preview.status,
preview.stop) via the MCP tool surface so that an agent can discover and
use them without out-of-band instructions. The config-overlay MCP entry,
the web-services instruction file, and the tray-side MCP handler MUST
all reference the same tool family.

#### Scenario: Agent discovers publish tools via tools/list
- **WHEN** an agent sends `tools/list` through the host-browser MCP server
- **THEN** the response includes `preview.publish`, `preview.status`, and `preview.stop`
- **AND** the deprecated flat names (`publish_local`, `service_status`, `service_stop`) are not listed but still answer `tools/call`
- **AND** the server identifies itself as `tillandsias-host-services`

#### Scenario: Config-overlay MCP entry points to the bridge
- **WHEN** the opencode config.json is inspected
- **THEN** the `host-browser` MCP entry command points to `mcp/host-browser.sh`
- **AND** the entry is enabled

#### Scenario: Web-services instruction documents the tool family
- **WHEN** the `web-services.md` instruction file is read
- **THEN** it documents `publish_local`, `service_status`, and `service_stop`
- **AND** it explains the safety model (project attribution from session, not request)

### Requirement: Plan expert preserves release constraints and dependency direction
<!-- req-id: b1b8bb45 -->

@trace order:606-e2hg

The forge plan expert MUST expose deterministic release-aware and
dependency-direction-aware queries. An explicit desired-release constraint MUST
be matched exactly and MUST survive in structured output; it MUST NOT be treated
as optional natural-language decoration. Upstream prerequisites and downstream
consumers MUST remain separate query primitives.

#### Scenario: Agent filters the active release
- **WHEN** an agent queries plan work with `desired_release: v0.5`
- **THEN** every returned packet has exactly `desired_release: v0.5`
- **AND** the JSON projection includes both `desired_release` and `release_target`
- **AND** a known release with no rows after the other constraints returns an empty result

#### Scenario: Agent asks what blocks a milestone
- **WHEN** an agent asks `what blocks forge-local-experts-milestone`
- **THEN** the expert returns that milestone's own direct unsatisfied `depends_on` prerequisites
- **AND** completed, obsoleted, and archived prerequisites are omitted as satisfied
- **AND** downstream packets that depend on the milestone are not returned
- **AND** the existing downstream `blocked-by` and closure primitives retain their direction

#### Scenario: Unsupported constraints fail explicitly
- **WHEN** an agent supplies an unknown release, unknown argument, missing value, or invalid argument type
- **THEN** the CLI returns a typed non-zero usage error
- **AND** the forge-plan MCP surface returns JSON-RPC `-32602 Invalid params`
- **AND** neither surface silently executes a broader unconstrained query

### Requirement: Plan expert ranks claimable next work deterministically
<!-- req-id: c4c79e45 -->

@trace order:606-xu52

The plan expert MUST expose a `plan_next` selector returning at most FIVE
cited, release-aware, role-compatible, dependency-clear, unleased claimable
packets, ranked by the committed tuple (priority, release-targeted first,
order). The release MUST default from the folded `## ACTIVE RELEASE`
declaration; milestones and criteria holders MUST never be offered as claims;
an empty result MUST be the typed `unsupported: no claimable work` refusal.
The natural aliases are exactly `what's next?` and the
`what <release> work can I do on <role>?` family, and the rendered answer
MUST stay within the committed byte budget.

#### Scenario: Cold agent asks what's next
- **WHEN** an agent with a fresh context asks `what's next?`
- **THEN** at most five ready packets are returned in deterministic tuple order
- **AND** every row is cited to its winning source and carries a ranking reason and a concrete next action
- **AND** packets with unmet dependencies, live leases, claimed file scopes, incompatible roles, milestone kinds, or criteria-holder status are excluded

#### Scenario: No claimable work is a typed refusal
- **WHEN** the filters leave zero eligible packets
- **THEN** the answer is `unsupported: no claimable work ...` naming the release and role constraints
- **AND** no unscoped or widened query runs silently

### Requirement: Generic project expert bootstrap is zero-intervention
<!-- req-id: 7bf21547 -->

@trace order:606-z389

The forge MUST bootstrap a project expert surface for an ARBITRARY mounted
project without manual registration, configuration, or repository-type
knowledge from the caller. The canonical project location is resolved in
order: `TILLANDSIAS_PROJECT_PATH` when set; else
`/home/forge/src/${TILLANDSIAS_PROJECT}`; else the working directory. Git-ness
MUST be a detected, reported property — never a precondition. The Tillandsias
plan expert remains an additive specialization: its presence upgrades the
surface, its absence never degrades the generic contract below C2-C5 of the
design record.

#### Scenario: Fresh non-Tillandsias project gets a warmed surface
- **WHEN** a forge launches with `TILLANDSIAS_PROJECT_PATH` naming a project with no `crates/tillandsias-plan`
- **THEN** the generic discovery pass indexes the checkout without any manual step
- **AND** `project_answer` returns cited project type, structured status, discovered commands, and next actions
- **AND** the plan-expert state is `ready` when the image's `tillandsias-plan` answers, because such a project has nothing to build
- **AND** it is `degraded(no-plan-crate)` only when that binary is missing or cannot answer, without making the generic surface unavailable

#### Scenario: Non-git directory is a supported shape
- **WHEN** the project path is a readable directory that is not a git repository
- **THEN** discovery completes and reports a named not-a-git-repository property
- **AND** no bootstrap step fails or blocks on the absence of git metadata

### Requirement: Project index is ephemeral and rebuilt from the active checkout
<!-- req-id: aa58caaa -->

@trace order:606-z389

The generic project index MUST live under the tmpfs experts state directory,
MUST be built at launch, MUST refresh on commit where a git hook path exists
and at every launch for all project shapes, and MUST die with the container.
No learned or discovered project state may persist across sessions, land on
persistent per-project volumes, or leak into images.

#### Scenario: Index dies with the container
- **WHEN** a forge shuts down and a new one launches on the same project
- **THEN** the new session's index is rebuilt from the freshly mounted checkout
- **AND** no stale discovery survives from the previous session

### Requirement: Host-session experts refresh on commit, env-gated
<!-- req-id: fec4b183 -->

@trace order:685-yidq, order:682-z5h8

The ephemeral, dies-with-the-container lifecycle above governs the FORGE
container. A HOST-session expert — the plan/project expert wired directly into
a bare-metal dev host or a git-mirror container via `.mcp.json`, reading a
persistent checkout rather than a tmpfs index — has a different lifecycle: it
is NOT ephemeral, so it does not rebuild at "launch" the way a forge does, and
its index can therefore go stale between sessions (the class behind order
682-z5h8, where a host expert served a checkout twelve days behind the working
tree). On hosts that carry expert infrastructure, the host expert index MUST
refresh on commit.

The refresh MUST be gated on the environment variable `TILLANDSIAS_HOST_EXPERTS`:

- When it is set to a non-empty value, the host's `post-commit` hook (installed
  by `scripts/install-hooks.sh`) MUST run the same refresh body the forge uses
  (`scripts/hooks/post-commit-expert-refresh.sh`, order 396): rebuild the plan
  binary when its crate sources changed, keyed to the committed revision, and
  never block the commit.
- When it is unset — GitHub CI, a plain end-user checkout, a transient clone —
  the refresh body MUST be a bounded no-op that performs no rebuild and records
  no work. The gate is fail-safe: absent means do nothing.

Only machines that carry expert infrastructure and want their host index kept
fresh set the variable (a bare-metal dev host exports it from the login
profile; a git-mirror container exports it in its environment). Unconditional
host bodies (e.g. dashboard refresh) MUST NOT be placed behind this gate.

#### Scenario: A commit on a gated host refreshes the host expert
- **WHEN** `TILLANDSIAS_HOST_EXPERTS` is set and a commit changes `crates/tillandsias-plan/`
- **THEN** the installed post-commit hook runs the expert refresh body
- **AND** the plan binary is rebuilt from the committed revision without blocking the commit

#### Scenario: A commit on an ungated host or CI does nothing
- **WHEN** `TILLANDSIAS_HOST_EXPERTS` is unset
- **THEN** the post-commit hook's expert body is a bounded no-op
- **AND** the unconditional dashboard-refresh body still runs

### Requirement: Generic expert readiness is machine-readable and never blocks launch
<!-- req-id: 965518ce -->

@trace order:606-z389

The generic engine MUST publish its own state line
`project-expert: ready | building(<n>s) | degraded(<reason>)` with a CLOSED
reason vocabulary (`no-project-path`, `unreadable-path`, `index-failed`,
`not-built`), parallel to and never mutating the pinned plan-expert grammar.
Harness launch and user prompts MUST NOT wait on discovery; overruns render
the same abandoned-build degradation the plan expert uses.

#### Scenario: Discovery failure is a named state, not a hang
- **WHEN** the project path is unreadable or discovery fails
- **THEN** the state renders `project-expert: degraded(<reason>)` from the closed vocabulary
- **AND** the harness session proceeds normally with the degraded state visible to agents

### Requirement: project_answer is one uniform cited surface with a deterministic fallback
<!-- req-id: 996e42e7 -->

@trace order:606-z389

A single `project_answer` surface MUST answer project questions in the
ratified envelope for every project shape, routing internally to the
specialized plan/methodology engines when present and to the generic index
otherwise — the caller never selects a project-specific tool. When local
inference is unavailable, the deterministic subset (type, status, commands,
layout, actions) MUST still answer from the index alone; everything else is
the typed refusal. Citations are deterministic-layer products in every
configuration.

#### Scenario: One question, any project
- **WHEN** an agent asks `what's next?` through `project_answer`
- **THEN** a Tillandsias-shaped project answers via plan_next and any other project answers from the generic index
- **AND** both answers are cited envelopes verifiable with `verify-answer`

#### Scenario: Inference outage keeps the deterministic subset
- **WHEN** no local inference endpoint is available
- **THEN** deterministic questions still answer with citations
- **AND** questions needing synthesis return `unsupported:` rather than an uncited guess

### Requirement: Every citation names the frame it was read in, and the reader's position is derived rather than assumed
<!-- req-id: b79f6094 -->

@trace order:801-g9nn

A citation's line range is meaningful only relative to a version of the file,
so every citation MUST carry the commit its span was extracted from. A
retrieved answer served from a shared index MUST carry the index's build
commit, never the reading process's HEAD.

The relationship between a reader's checkout and an answer's commit MUST be
DERIVED from the commit graph and reported from the closed vocabulary
`same | behind | ahead | diverged | unfetched | unknown`. It MUST NOT be
expressed as a version number: git is a partial order, two concurrent branches
are genuinely unordered, and `diverged` is a verdict no monotonic counter can
carry. `unknown` MUST NOT be treated as agreement, and the relation MUST be
omitted rather than defaulted when no reader has identified itself.

A citation the reader cannot resolve MUST be distinguished from a fabricated
one by re-reading its span at the commit it names. A span that holds there is
reported as STALE with the frame that explains it; a span that holds at no
commit — including one the reader has never fetched, where the question cannot
be asked — remains a hard violation. Naming a commit MUST NOT excuse a
citation that no commit substantiates.

#### Scenario: A citation from the reader's future
- **WHEN** an expert answers from a commit the asking agent has never fetched, as a mirror-backed index shared by concurrent harnesses routinely allows
- **THEN** `verify-answer` reports the relation as `behind` or `unfetched` and the citation as stale rather than unresolvable
- **AND** the finding names the commit at which the span verifies, so the reader's action is to fetch rather than to distrust the answer

#### Scenario: A span that moved under the reader
- **WHEN** a cited file still exists and the cited range is in bounds, but the lines now say something else
- **THEN** the drifted path is named and the reader is told those line numbers are not valid in its checkout
- **AND** the answer is not reported as fabricated, because it was true in the frame it was computed in

#### Scenario: A fabricated citation carrying a commit
- **WHEN** a citation's span holds neither in the reader's checkout nor at the commit it names
- **THEN** it is refused as a violation with no reduction in severity for naming a frame

#### Scenario: Uncommitted edits count as drift
- **WHEN** the reader's HEAD equals the answer's commit but a cited file has uncommitted changes
- **THEN** the relation is `same` and the file is still reported as drifted, because the reader will open the working tree and not the commit


### Requirement: local-experts agent is grounded-endpoint only
<!-- req-id: 566a2ebe -->
The `local-experts` OpenCode agent (dev `opencode.json` and the forge
overlay config) SHALL point at the grounded `expert-serve` loopback endpoint
(`tillandsias-experts` provider, baseURL `http://127.0.0.1:11436/v1`) and
SHALL NOT point at a raw model. Its prompt SHALL state the actual contract —
answers are cited envelopes verified against the published spec index, and
refusals are typed `unsupported:` completions — rather than an EXPERIMENTAL
/ ungrounded disclaimer.

#### Scenario: agent model routing
- **WHEN** an OpenCode session activates the `local-experts` agent
- **THEN** its requests go to `tillandsias-experts/<domain>` on the
  loopback grounded endpoint, where the model id selects the domain
  (all|spec|code|methodology|cheatsheet), never directly to `ollama/*`

#### Scenario: honest prompt
- **WHEN** the agent describes its own answers
- **THEN** it states that citations are verified and refusals are typed,
  and directs deterministic single-node questions to the forge-plan MCP
  tools — it no longer describes itself as ungrounded

#### Scenario: endpoint absent
- **WHEN** `expert-serve` is not running on the configured loopback port
- **THEN** the agent's requests fail fast at connect and the instruction
  files direct the agent to the forge-plan MCP experts — a dead endpoint
  never silently reroutes to a raw model

#### Scenario: forge lifecycle is fail-soft
- **WHEN** a forge launches from a checkout whose installed
  `tillandsias-plan` predates the `expert-serve` subcommand
- **THEN** the lifecycle block's capabilities probe skips the launch
  silently (logged to the lane log) and forge launch is never blocked

## Litmus Tests

### Test: tillandsias-inventory command completeness
- **Setup**: Launch forge container
- **Action**: Run `tillandsias-inventory --help` and `tillandsias-inventory --json`
- **Signal**: Output lists installed toolchains (rust, go, python, node, java, c/c++)
- **Pass**: Help mentions `--json`; JSON output is parseable and includes 6+ toolchains with versions
- **Fail**: Missing toolchains, malformed output, or version query fails

### Test: tillandsias-services enclave discovery
- **Setup**: Launch forge with proxy, git, inference services active
- **Action**: Run `tillandsias-services` inside forge
- **Signal**: Lists 3+ services with network endpoints
- **Pass**: proxy (http:3128), git-daemon (9418), inference (11434) all reachable; endpoints correct
- **Fail**: Services missing, unreachable, or wrong ports

### Test: tillandsias-models inference availability
- **Setup**: Launch inference container with T0/T1 models baked; optionally lazy-pull T2
- **Action**: Run `tillandsias-models` and `tillandsias-models --json`
- **Signal**: T0 (qwen2.5:0.5b), T1 (llama3.2:3b) always listed; T2+ shown if available
- **Pass**: Correct models listed by tier; JSON output is parseable
- **Fail**: Models missing or incorrect tier

### Test: Welcome banner on terminal entry
- **Setup**: Attach forge with `tillandsias attach /path/to/project --terminal`
- **Action**: Observe initial shell prompt
- **Signal**: Banner displayed before prompt
- **Pass**: Banner mentions discovery commands, is colorized, non-intrusive; doesn't block
- **Fail**: Banner missing, blocks input, or appears after other output

### Test: Help command consistency
- **Setup**: Run `tillandsias-inventory --help`, `tillandsias-services --help`, `tillandsias-models --help`
- **Action**: Compare output format and structure
- **Signal**: All help texts follow same template (usage, subcommands, examples)
- **Pass**: Consistent format across all commands; examples are runnable
- **Fail**: Inconsistent format, missing subcommands, or examples contain typos

### Test: Plan expert release and upstream query semantics
- **Setup**: Build the real `tillandsias-plan` binary and launch `forge-plan.sh` over stdio
- **Action**: Query v0.5 Linux work, query the experts milestone's blockers, and seed unknown release/argument constraints
- **Signal**: Structured release fields, exact release rows, direct unsatisfied prerequisites, and typed JSON-RPC errors
- **Pass**: No result leaks another release or reverses the dependency direction; every seeded invalid constraint is refused
- **Fail**: A constraint is ignored, a downstream consumer is returned as an upstream prerequisite, or the MCP wrapper reports invalid parameters as a successful tool result

### Test: Plan next deterministic selector
- **Setup**: Build the real `tillandsias-plan` binary; use the committed fixture corpus at `openspec/litmus-tests/groundtruth/fixtures/plan-next/` and the live ledger
- **Action**: Grade `expert-groundtruth-plan-next.yaml` against the fixture; call `plan_next` through `forge-plan.sh` with a valid role/limit, an over-cap limit, and an unknown argument
- **Signal**: Adjacency-ordered rows matching the committed ranking tuple, a five-row cap against six eligible packets, a typed no-work refusal, a verifiable served envelope, and JSON-RPC `-32602` on invalid constraints
- **Pass**: All fixture cases green; the served exact envelope verifies; every invalid constraint is a protocol error with one telemetry row per call
- **Fail**: Row order varies between runs, an excluded class (milestone, criteria holder, lease, claimed file scope, unmet dependency, foreign release, incompatible role) is offered as a claim, or the cap or refusal grammar breaks

## Implementation Notes

Originally created retroactively during the traces-audit refactor; since the
2026-08 EXPERTS wave (orders 606-e2hg, 606-xu52, 606-z389) this spec ACTIVELY
governs the forge expert surface: release/dependency query semantics, the
deterministic plan_next selector, and the generic-project bootstrap contract.
The design record for the generic contract is
`plan/issues/generic-project-expert-bootstrap-design-2026-08-07.md`.

## Sources of Truth

- `cheatsheets/runtime/podman.md` — Podman reference and patterns
- `cheatsheets/architecture/event-driven-basics.md` — Event Driven Basics reference and patterns

## Observability

```bash
git log --all --grep="forge-environment-discoverability" --oneline
git grep -n "@trace spec:forge-environment-discoverability"
```
