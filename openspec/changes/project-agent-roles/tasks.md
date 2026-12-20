# Tasks: project agent roles (2995-rs36)

Nothing is built. Rows are filed from this list.

- [x] 0. Operator review of the wording and the three questions. The answers are in design.md, section 9.
- [ ] 1. Test, on the pinned Claude Code and OpenCode versions in a forge, that a generated agent cannot use a tool
      outside its list and stops at its turn limit. Record the result here. A limit that fails is `prompt-only`. Size S.
- [x] 2. `tillandsias-plan roles check`: the schema, the refusals, the path rule, the call graph. Fixture with one arm for
      each refusal. Size M.
- [x] 3. `tillandsias-plan roles render` for Claude Code and OpenCode, as a pure function with recorded outputs. Size M.
- [x] 4. The two entrypoints write the rendered roles at start, behind a host-only flag that is off, with an off-proof
      test and a row that carries the flag's deadline. Size M. The flag is `TILLANDSIAS_AGENT_ROLES`; see design.md section 6.
- [ ] 5. First-turn cost: count roles in the OpenCode first-turn measurement and put them first in each slim tier's drop
      order. Size S.
- [ ] 6. The Lean project declares its planner and prover, and one problem is run with them. The operator turns the flag
      on or the feature is removed. Size S.
- [ ] 7. Codex and Copilot: look for a tool limit that can be tested. Offer roles there only if one holds. Size S.

Order: 0, then 1 and 2 at the same time, then 3, 4 and 5, then 6. Task 7 is independent.
