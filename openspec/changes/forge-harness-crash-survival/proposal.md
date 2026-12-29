# Proposal — forge-harness-crash-survival

- **Builds on:** `graceful-shutdown`, `credential-refresh-liveness`, `forge-sleep-and-wake`, and `plan/issues/forge-opencode-bun-segfault-2026-07-27.md`.
- **Design only.** No code lands with this change.

## Why

On 2026-12-27 at 06:38:01Z the Copilot lean forge on macuahuitl (lane lean-4) died mid-session. The Copilot CLI 1.0.129 binary took SIGSEGV with a core dump, after running for 9 h 29 min. Memory peaked at 3 GB, so it was not OOM. It is an upstream crash, the second recorded one after the OpenCode/Bun segfault of 2026-07-27.

Tillandsias turned that one process crash into a total loss:

1. The session wrapper returned, so the container exited, and `--rm` removed it together with its lean-pool sibling. `/home/forge/src` is a RAM tmpfs, so every unpushed commit and every uncommitted edit was destroyed with no chance of recovery.
2. The final credential harvest failed ("final credential harvest failed; rerun the provider login …"), so the next launch may need a sign-in that a healthy exit would not.
3. Nobody was told. The operator found out by looking at the window, and the only record of the cause was a coredump entry on the host.

## What changes

- A harness that exits abnormally (killed by a signal, or a core dump) does not take the forge's work with it. Before the container is removed, every repository under `/home/forge/src` that has unpushed commits or a dirty tree is preserved in the durable project cache.
- The credential copy that the live watcher already harvested is the one kept. A failed final harvest after a crash says whether the stored copy is current, instead of guessing that a login is needed.
- The tray reports a crashed harness once, in plain words: which agent, which forge, that it crashed rather than exited, and whether any work was kept and where.
- A crashed harness never restarts automatically. Relaunching stays the operator's choice.
