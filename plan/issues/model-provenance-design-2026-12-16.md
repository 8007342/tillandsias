# Model provenance on work products — design (2886-qv5i)

Status: DESIGN ONLY. Nothing here is implemented. No implementation starts
until the operator OKs this document.

Direction: operator, 2026-12-16, via coordinator macuahuitl. We want to know
which models produced each piece of work, so that we can compare local and
cloud models on speed and accuracy over time, and tune model choice and
context size from our own usage. This is metadata, not a gate. The methodology
stays agent-agnostic: no rule may depend on which model wrote a commit.

Reference case: tlatoani.net commit c8cc245 (2026-12-15) was made by the Local
Models lane (Router LemonadeLocal → lemon-coder on Qwen4-35B-A3B) and carries no
model trailer at all. Today there is no way to recover that from the repository.

## What exists today

`lib-common.sh::_install_agent_trailer_hook` installs a global
`prepare-commit-msg` hook in every forge. `install_project_guard_hooks` copies it
into the project's repo-local hooks dir. When `TILLANDSIAS_AGENT_NAME` is set,
it appends `Generated-By: tool=<opencode|claude-code|codex>`. It skips merge,
squash and amend commits, and is idempotent. See
`images/default/cheatsheets/concurrent-git/commit-attribution.md`.

The hook names the tool, never the model. The env var it reads is fixed at launch.
In OpenCode the model changes per agent and per turn, so an env var cannot carry
it.

## 1. Commit trailers, written by the forge

The hook writes the trailers. The model never writes them. The agent does not
need to cooperate, and it cannot forge or omit them by accident.

```
Generated-By: tool=opencode lane=local
Model: lemonade/Qwen4-35B-A3B@Q4_K_M agent=lemon-coder lane=local turns=14
Model: lemonade/Qwen3-4B@unknown agent=router lane=local turns=3
Lane: local
```

- **`Model:`** has one line per distinct (provider, model, version) that took
  part in the session since the previous commit on this branch in this forge.
  - Value: `<provider>/<model>@<version-or-quant>`, then `key=value` tokens
    (`role=`, `turns=`).
  - It follows the cheatsheet rule that trailer values are tokens, not prose.
- **`Lane:`** is `local`, `cloud` or `mixed`. It is derived from the providers:
  host Lemonade, Ollama or llama.cpp count as local, everything else as cloud.
- **Unknown values:** a field the source does not report is written `unknown`.
  It is never inferred from a name or a default.
  - If no session data can be read at all, the hook writes
    `Model: unknown reason=<no-session|unreadable|opt-out>`.
  - That keeps "we don't know" distinguishable from "nothing ran".
- **Existing trailers:** `Co-Authored-By:` written by the agent or the operator
  stays as it is. The hook adds trailers and never rewrites them.

### Where the hook reads the models from

The hook runs `tillandsias-model-provenance`. This is a small read-only helper
shipped in the forge image, so the hook itself stays tiny. The helper takes a
commit time window and prints the trailer lines.

The window runs from this branch's previous commit made in this forge (time
read from git) to now.

| Source | What it reads | Notes |
|---|---|---|
| OpenCode | its local session store: per message, the provider id, model id and agent name, subagent sessions included | Router, lemon-coder, lemon-delegate and expert calls all appear as agents. The exact store path and schema must be measured on the pinned OpenCode version in slice 1. If the schema is unknown, the helper reports `unknown reason=unreadable`. |
| Claude Code | the session transcript JSONL: per assistant message, the `model` id, e.g. `claude-opus-5-5` | Subagents have their own transcripts under the same project dir. |
| Lemonade (host) | the router's per-request log: model plus the loaded checkpoint or quant | This is the only reliable source for `@quant`. OpenCode records only the name it asked for. |
| Codex / other | their session logs, when the format is known | Otherwise the trailer is `Model: <provider>/unknown@unknown`. |

The **expert MCP tools** (experts_retrieve, spec_answer) call an embedding
model and sometimes a local answer model. Those count when they ran inside the
window: `role=expert`.

## 2. The same provenance on other artifacts

- **Plan fragments** (`plan/index.d/*.yaml`) get an optional event field
  `models: ["lemonade/Qwen4-35B-A3B@Q4_K_M", …]` and `lane:`. The plan helper
  that files or updates a row fills it from the same helper.
  - The schema change is additive and optional.
  - The plan validators must accept it and must never require it.
- **OpenSpec change folders** get a `provenance:` front-matter block in
  `proposal.md` and `tasks.md`, written when the scaffolding command creates or
  updates them. It is never hand-edited.
- **FORGE_DIAGNOSTICS entries** get a single `models:` line in each entry
  header, written by the diagnostics writer.

In all three places the value is copied from the helper, not typed by the model.

## 3. Telemetry joined by commit sha

The post-commit hook appends one record per commit to
`~/.cache/tillandsias/provenance/<project>.jsonl`, keyed by the commit sha:

- **For each model:** tokens in and out, and request count.
- **Wall time by phase:** plan, edit, test, push. Phases are split by
  tool-call type.
- **Tool calls:** count per tool.
- **Failures:** retries, refusals, and not-ready backoffs.
- **Context:** the context size used against the window configured for that
  model.

The accuracy signal is joined later, from facts the repo already has: the
landing queue's outcome for the sha's work ref (landed green, evicted with a
reason, or reverted later, found by a `git revert` of the sha). It is never
self-reported by the agent.

- **Local only.** The file stays on the host and in the forge cache mount, and
  is never pushed.
- **What is stored:**
  - No prompt text, no file contents, no user identifiers: counts, ids and
    times only.
  - Commit subjects are not stored; the sha is the join key.
- It follows the forge log-scope ruling, `external-logs-layer`: the file is
  readable by the operator and the router, and not exposed to other forges.

## 4. How the router uses it later

This part is out of scope for the first PR and is listed only so the record
shape fits it.

- A weekly reducer groups records by task class (order kind and size, plus the
  touched-path family) and by model.
- For each group it reports:
  - median wall time
  - tokens per landed change
  - landed-green rate
  - eviction and revert rate
- The router reads the reducer's summary, never the raw log. It uses the
  summary as a tie-breaker when several models fit the lane:
  - it prefers the faster model when the accuracy gap is under a threshold;
  - it raises a model's ctx only when most refusals in a class are context
    overflows.
- Every routing change made this way is logged with the summary row that
  caused it. The operator can pin a model and override it.

## 5. Privacy and opt-out

- **Opt-out:** `TILLANDSIAS_MODEL_PROVENANCE=off` in the forge env, or a
  per-project `provenance: off` in the project seed.
  - When opted out, the hook writes `Model: unknown reason=opt-out` and no
    telemetry. The opt-out is itself visible, never silent.
  - When opted out, the trailer can also be suppressed fully with `=none`.
- **Trailer contents:** the trailers carry model ids only. Model ids are public
  names, not personal data. No account ids, org ids or session URLs are added by
  the hook. The Claude Code `Claude-Session:` trailer stays agent-written as
  today.
- **Without the agent's cooperation:** the hook is installed by the forge
  entrypoint through `core.hooksPath` and copied into the repo-local hooks dir,
  as today.
  - The agent never runs it and gets no say in it.
  - `--no-verify` does skip `prepare-commit-msg`. The landing queue can count
    work-ref commits with no `Model:` trailer as a metric, not a refusal: this
    is metadata, not a gate.

## Slices, after the operator's OK

1. **Helper and trailers.** Measure the OpenCode and Claude Code session
   formats, build the helper, extend the hook, write a red-first fixture, and
   replay the c8cc245 case.
2. **Provenance on artifacts.** Plan fragment field, OpenSpec front-matter, and
   the diagnostics line.
3. **Telemetry.** Post-commit JSONL and the outcome join.
4. **Router.** Reducer and router tie-break, under its own design review.

## Operator answers (2026-12-16, relayed by coordinator macuahuitl)

1. No proportions. Each model involved gets its own `Model:` line, which may be a
   little verbose: `<provider>/<model>@<version>`, then `role=` or `agent=`, then
   `lane=`. One aggregate `Lane: local|cloud|mixed` line follows. Few models are
   expected per commit.
2. Keep the lines on squash. The landing queue concatenates the `Model:` lines and
   removes duplicates.
3. This is part of the FORGE methodology, so it applies to every project worked in a
   Tillandsias forge, not only to Tillandsias. It ships through the forge's
   methodology and instructions overlay and through the image's
   `prepare-commit-msg` hook. The opt-out stays per project.

Slice 1 measures OpenCode's session store. For Claude Code, the model id comes
from its own environment and transcript.
