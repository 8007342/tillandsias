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
task calls at once), each with its own expert questions. Keep one editor per
file; parallel helpers read, search, test and summarize.
