# Forge facts (each one cost a past agent many turns)

You are in a Tillandsias forge: an isolated container with the project checked
out, a git mirror, and no credentials of your own.

- **No `gh`, no GitHub credential, by design.** Do not run `gh auth`, look for
  tokens or try to open a pull request. Landing is: `git push origin
  work/<order>`, then publish your `READY:` event to trunk with
  `scripts/push-plan-fragments-to-trunk.sh`. When the push and the READY event
  are on origin, **report and stop**.
- **`tillandsias-plan` is the toolbox.** `tillandsias-plan --help` lists every
  command. Lua scripts need its sandbox: run them as `tillandsias-plan script
  run scripts/lua/<x>.lua -- <args>`; plain `lua` cannot load `common.*`.
- **The shell is already non-interactive.** Pagers, editors and credential
  prompts are off (`GIT_PAGER=cat`, `GIT_TERMINAL_PROMPT=0`, ...). Write plain
  `git log`, `git commit -m`, with no `CI=true ...` prefix.
