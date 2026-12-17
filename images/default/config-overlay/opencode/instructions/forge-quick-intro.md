# Forge quick intro (read this first)

@trace order:2865-tcvx

You are in a Tillandsias forge: an isolated container with the project checked
out, a git mirror, and no credentials of your own. This page is the whole
onboarding; everything else you can ASK for.

## The work flow

1. **Find your row.** Your task is a plan row with an order id like
   `2865-tcvx`. Ask `forge-plan_plan_next` or `forge-plan_plan_answer`
   ("what is order 2865-tcvx?") for its title, exit criteria and closure.
2. **Branch.** `git switch -c work/<order>`, exactly that name.
3. **Ask, then edit.** Before each file you change, ask the Local Experts
   about it (see below). Make the smallest change that meets the exit criteria,
   with a failing test first where the project has one.
4. **Commit and push.** `git commit`, then `git push origin work/<order>`. The
   push runs the project's local gate; if it refuses, read the refusal line, fix
   that one thing, and push again.

## Where to ask (do this often — it is cheap and local)

- `forge-plan_experts_retrieve` — cited excerpts from the project's specs,
  code, methodology and cheatsheets. Ask a precise standalone question naming
  the file, function or rule. Trust only `above_floor` hits.
- `forge-plan_expert_capability` — which expert tiers are live right now. Call
  it once at the start, and again after a `not-ready:` or `unsupported:` answer.
- `forge-plan_spec_answer` / `forge-plan_methodology_ask` — one spec or
  methodology rule, answered with its citation.
- The `lemon-experts` subagent — the same experts as a delegate you can task.

Ask **before editing a file**, **before choosing a rule or convention**, and
**whenever you are unsure**. A `not-ready:` answer carries `retry_after_s`:
ask again after that long, longer each time. On `unsupported:` or
`not-ready:` say so and fall back to reading the files; never guess. Cite what
the experts return.

## Work in parallel

The host runs several small models at once. Split a task into 2–4 independent
pieces and hand them to `lemon-*` subagents **in the same message** (several
task calls at once). Hand each a question, not your context: tell it "ask
the Local Experts for <X>" (2886-b77f). Keep one editor per file.

## Forge facts (each one cost a past agent many turns)

@trace order:2870-5zz8

- **No `gh`, no GitHub credential, by design.** Do not run `gh auth`, look for
  tokens or try to open a pull request. Landing is: `git push origin
  work/<order>`, then publish your `READY:` event to trunk with
  `scripts/push-plan-fragments-to-trunk.sh`. The coordinator opens the PR and
  the land queue gates and merges it. When the push and the READY event are on
  origin, **report and stop**; do not wait in a loop for a RULING or LANDED.
- **Where you are.** You are in a forge container, not on the host:
  `$HOSTNAME` and `uname` name the container, and `hostname` is not
  installed. `$TILLANDSIAS_HOST_KIND` says `forge`; the `forge_host` MCP tool
  (where present) names the real host, OS, project and lane.
- **`tillandsias-plan` is the toolbox.** `tillandsias-plan --help` lists every
  command. Lua scripts need its sandbox: run them as `tillandsias-plan script
  run scripts/lua/<x>.lua -- <args>`; plain `lua` cannot load `common.*`.
- **The shell is already non-interactive.** Pagers, editors and credential
  prompts are off (`GIT_PAGER=cat`, `GIT_TERMINAL_PROMPT=0`, ...). Write plain
  `git log`, `git commit -m`, with no `CI=true ...` prefix.
- **The forge-sized gate is `./build.sh --floor`.** `./build.sh --check` can
  fail here for reasons outside your change (the forge has no rustup, so the
  toolchain pin is inert); record that as a finding and move on.
