# Local notes in the generated openspec files

`openspec update` rewrites every generated command and skill file, so a note
written into one by hand is lost at the next bump. Keep it here instead:
`scripts/lua/openspec-pin.lua` `bump` puts each block back below its file's
frontmatter, and `drift` fails while one is missing. To change a note, edit the
block and the file together.

<!-- overlay: .claude/skills/openspec-apply-change/SKILL.md -->
> **Disk preflight (order 1878-2cwt, D5).** Before creating a worktree or
> starting a build, run
> `tillandsias-plan disk-preflight --repo <checkout> --target <where it writes>`
> (add `--l0` for the forge's source tmpfs). It removes only clean, pushed
> worktrees, oldest first. On `refused:disk-low:...` stop and report it;
> do not delete anything by hand.
<!-- /overlay -->
