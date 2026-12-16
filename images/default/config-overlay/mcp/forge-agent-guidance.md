<!-- @trace order:1724-kcj4 — forge-wide guidance for every coding agent in a Tillandsias forge.
     ONE source, linked by agent-profile.sh (link_forge_agent_guidance) as each harness's
     USER-level instructions: ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md, ~/.gemini/GEMINI.md and
     ~/.config/opencode/AGENTS.md; copilot gets it as $COPILOT_HOME/copilot-instructions.md
     (entrypoint-forge-copilot.sh, 2067-faum). A project's own CLAUDE.md / AGENTS.md still loads on top. -->

# Working in a Tillandsias forge

These notes apply to every project in this forge. Your project's own instructions come first wherever they disagree.

## Local Experts: ask them first

<!-- tillandsias:local-experts (order 2886-j7yf) -->
This forge runs Local Experts on this computer. They are the fastest way to build context, so ask them before you grep or read whole files. They are tools of the `forge-plan` MCP server (in Claude `mcp__forge-plan__<tool>`, in OpenCode `forge-plan_<tool>`):

- `experts_retrieve`: cited excerpts for one standalone question that names the file, function, spec or rule. Trust only hits with `above_floor: true`, and read the cited span before you act on it.
- `spec_answer`: one spec requirement, answered with citations.
- `methodology_ask`: one project rule or workflow question.
- `expert_capability`: call it once at the start to see which answers this session can give.

On `unsupported:` or `not-ready:`, say so and fall back to reading the files. Never guess. `not-ready:` carries `retry_after_s`.

**Sub-agents ask too (order 2886-b77f).** Hand a sub-agent a question, not your context: tell it "ask the Local Experts for <X>" and let it build its own context. Passing your whole context down is slower and costs the sub-agent its own budget.

## Tooling language: Lua > Rust > Go

When you write a script, a helper or a tool for this project, use Lua first, then Rust, then Go. Use Python only when a library you need forces it. All three are always installed here: `lua` (5.4, with `lfs` and `lpeg`), `cargo` and `rustc`, and `go`. Python, Perl and the others stay installed, so a project that already uses them still works.

Why: a forge has a fixed memory budget shared by every process in it, and Python's `multiprocessing` starts a full interpreter per worker. One forge stalled on exactly that. A Lua script stays small, and Rust or Go give you real threads in one process. For a quick edit across several files, `lua-edit` is already on PATH.

## Stopping a process

To stop a process, find it with `pgrep`, then kill it by its PID, skipping your own shell (`$$`).

```bash
pgrep -af vite        # list the candidates with their command lines
kill 4242             # stop the one you mean, by PID
```

Don't use `pkill -f` or `killall -r`. Your command runs as `bash -c "<your command>"`, so the pattern you pass is also in your own shell's command line, and the kill ends your own shell along with the target (exit status 144). In Claude, the forge's command check refuses both.

## Generating images

`image.generate` runs the biggest model already on this computer unless you name a `tier`; any tier up to what the computer can run may be named directly. The only thing it asks about is downloading a model's files the first time: the result is `consent_required` (or carries `bigger_tier_offer`) with an `ask` sentence naming the one-time download in GB and minutes. Show the user that sentence exactly as written. Only if they say yes, call `image.generate` again with the same prompt, that `tier` and its `consent_token`. A token works once; the yes holds for this computer, so that tier never asks again. Never start a download on your own: without a token you get `consent_required` and nothing runs.

## Host tools: which one starts what

One MCP server, registered as `host-browser`, carries every host-side tool. The names are grouped by what they do, and the server's `initialize` reply (or `tillandsias.index {}`) lists them:

- `preview.*` — this project's local web preview at `www.<project>.localhost`. `preview.publish` STARTS a sibling web container; `preview.status`, `preview.reload`, `preview.stop`, `preview.logs` act on it. For a framework dev server, run it inside the forge instead.
- `toolchain.*` — `toolchain.prepare` STARTS a one-time build of a shared toolchain image (flutter); the `flutter` command calls it for you.
- `image.*` — `image.generate` generates images locally (stable-diffusion.cpp; starts the engine on the host GPU queue on first use).
- `studio.*` — the headless ComfyUI pipeline: `studio.run_workflow` and `studio.key_footage` queue GPU work in the project's studio container (it must be running: call `studio.start {}` first, no relaunch; `studio.status {}` says whether it is up). `studio.start` returns a `window_url`: `browser.open {url: window_url, dev: true}` opens the SAME studio in a window the operator can use with you; `studio.validate_family`, `studio.finish_pixels`, `studio.contact_sheet` start nothing.
- `browser.*` — `browser.open` STARTS a browser window on the host (the forge has no browser binary); the rest drive it.
- `cloudflare.*` — read-only views of the operator's Cloudflare account; call `cloudflare.scope_probe` first.
- `queue.*` and `watch.*` — heavy work waits its turn. Run any compile, test suite, image build or batch that uses many cores or several GiB through `queue.submit` (an argv, no shell, with a `class` of light, build or heavy) instead of starting it yourself: a job started outside the queue is not protected and can stall every project on this computer. Make each job idempotent and bundle it: a job may be stopped for memory and started again from its beginning, so split long suites into bundles of about 30 minutes, each safe to rerun, and say `idempotent: true`; say `idempotent: false` only for a command that must never run twice (it is run once, and reported failed if stopped). Wait with `watch.wait {ticket}` (up to 9 minutes per call), never with a sleep loop.
- `webstudio.*` — the visual co-edit studios (GrapesJS, Decap, Tina, Puck); when the user asks to load or open the project in an authoring tool, a studio or a visual editor, call `webstudio.options {}` and then `webstudio.open {studio: <id>}` yourself. Choose by each option's `good_for` / `not_for` against what the user wants to change (page layout, markdown content, React components, images): take the `[Recommended]` one unless the request is in its `not_for`, and when none is recommended pick the best fit and say why, or offer the two best fits. The tray STARTS the studio and opens the operator's dev Chromium window. The reply's `window_url` opens the same page for you with `browser.open {url: window_url, dev: true}`. Never hand the user a terminal command for it.

The flat names `publish_local`, `service_status`, `service_stop`, `service_reload`, `service_logs`, `toolchain_prepare`, `studio_options`, `studio_open`, `studio_changes`, `studio_publish_request` still work for one release as deprecated aliases; prefer the namespaced names.
