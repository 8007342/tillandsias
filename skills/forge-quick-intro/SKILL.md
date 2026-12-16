---
name: forge-quick-intro
description: Jumpstarts an agent's awareness of the pre-configured Forge environment using a tiny amount of tokens.
---

# Forge Quick Intro

**Purpose:**
Immediately bootstrap a new agent's awareness of the Forge environment. Instead of wasting tokens exploring the environment to see what compilers and tools are installed, agents should read this brief intro.

**Where you are:** you are in a Tillandsias forge: a container, not the host. `HOSTNAME`, `uname` and `/etc/os-release` describe the container. The host you run on, its OS, the project and your lane are one call away: the `forge_host` tool on the forge-plan MCP server, or `tillandsias-plan script run scripts/lua/probe-forge-host.lua`. The same line opens `.forge-startup-context.md`. `unknown` means the launcher could not tell, so do not guess. You push with git, not gh.

**The Forge Environment is fully loaded. You DO NOT need to install or search for these tools. They are ready to use:**
- **Compilers & Languages:** Rust, Cargo, Java (OpenJDK), Python 3, Node.js, Go, Dart, and Flutter.
- **Web & Browsers:** The forge has **no browser binary** (no Chrome, Chromium or Firefox), by design. Browser windows open on the HOST: call `browser.open {"url": "http://<service>.<project>.localhost/"}` on the `host-browser` MCP server, and add `"dev": true` to debug your own lane's page over CDP. If host-browser is unreachable, check the page with `curl -fsS http://<service>.$TILLANDSIAS_PROJECT.localhost/` and give the user that URL to open. Playwright fetches its own browsers per project (`npx playwright install`).
- **Tools:** Git, GitHub CLI (`gh`), `curl`, `wget`, `jq`, `ripgrep`, `fd-find`, `bat`, `yq`, `just`, etc.
- **Package Manager:** `dnf` (`microdnf`) is available for additional packages if absolutely needed, though most dev tools are already present.
- **Safe Mode:** You are operating in a highly permissive "YOLO" environment designed for autonomous coding.
- **Ephemeral Architecture:** The project workspace is mounted inside the container at `/home/forge/src/<project>` on an ephemeral RAM tmpfs (`mode=0777`). The host filesystem is never touched (`HOST/src/<anything>` is never created).
- **Work Persistence:** The forge container and RAM tmpfs are completely ephemeral. Any uncommitted or unpushed work is permanently lost upon container exit or teardown. Always commit and push every change (`git push` routes to the mirror), and verify with `tillandsias-plan script run scripts/lua/check-forge-findings-persisted.lua`.
- **Heavy work waits its turn:** run builds, test suites and batches through `queue.submit` on `host-browser` (an argv and a class), not as a bare command; a job outside the queue can stall every project on this computer. Make each job idempotent and bundle it into pieces of about 30 minutes that are safe to rerun from the start (`idempotent: true`). Wait with `watch.wait`, never a sleep loop.
- **Vocabulary:** `methodology/glossary.yaml` is binding: use its terms, and ask `methodology_ask "what does <term> mean"` when a word is unclear.
- **Project status:** ask, don't grep — forge-plan MCP tools (`plan_answer`, `plan_next`, `plan_status`, `methodology_ask`, `spec_answer`) or Local Experts mode (grounded `expert-serve`). Check `.forge-startup-context.md`'s `experts_state` / `expert_capability` lines first; when degraded or unsupported, the `plan/` files are the recorded fallback.
- **Local Experts first, sub-agents too (2886-b77f):** they are the fastest way to build context. Hand a sub-agent a question, not your context: tell it "ask the Local Experts for <X>" and let it build its own context.

**Directive:**
Assume all standard modern development tools are in your `PATH`. When instructed to "build an app" or "compile a project", proceed immediately to coding and executing rather than searching the file system for the compiler binary. Commit and push all progress before concluding your session.

