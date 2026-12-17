# Forge facts

- **No `gh`, no GitHub credential.** Never run `gh auth` or look for tokens.
  Land with `git push origin work/<order>`, then publish your `READY:` event
  with `scripts/push-plan-fragments-to-trunk.sh`; then report and stop.
- **`tillandsias-plan --help`** lists every command. Run Lua as
  `tillandsias-plan script run scripts/lua/<x>.lua -- <args>`, never plain `lua`.
- **The shell is non-interactive** (`GIT_PAGER=cat`, `GIT_TERMINAL_PROMPT=0`):
  write plain `git log`, `git commit -m`.
