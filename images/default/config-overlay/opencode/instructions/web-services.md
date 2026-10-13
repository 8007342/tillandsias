# Web servers inside the Tillandsias forge

You are running inside a **Tillandsias forge container**
(`TILLANDSIAS_HOST_KIND=forge`; your project is `$TILLANDSIAS_PROJECT`).

**Only services published with `publish_local` get a URL.** The router
routes nothing else. A dev server you start in this forge is NOT reachable
from the user's browser, whatever port or address it binds, so never hand
the user a URL for one (order 1662-udb3).

## "Show / open / serve / host / publish the project" → `publish_local`

Do **NOT** run a server in the forge for the user to open. A web service
lives in a **sibling container** on the enclave, managed by the host.
Delegate through the Tillandsias MCP tools (the `host-browser` MCP server
carries them):

- `publish_local {"category": "WEB", "runtime": "auto"}` — the host
  selects the managed static or local-Wrangler profile for this authenticated
  lane's live worktree and returns its actual local preview URL, e.g.
  `https://www.<project>.localhost:<preview port>/`. Hand the user exactly the
  URL it returns. `auto` is the default; `static` and `wrangler` are the only
  explicit choices. Re-publishing reconciles the same service.
- `service_status {}` — the published service's state, and after a
  failed publish its `last_failure`: step, reason, time and `remedy`
  (`agent`: fix or build the project; `host-retry`: call again;
  `operator`: tell the user). A `source_not_found` reason names what
  the host looked for; when it says an assets directory does not exist
  yet, build the project first (in this forge), then publish again.
- `service_reload {"category": "WEB"}` — restart/reload the existing
  preview runtime while retaining its authenticated lane and live source.
- `service_stop {"category": "WEB"}` — stop it and remove its route.

The preview serves the project's **built** output. The host never runs your
project's build or dev commands: build here, then publish.

Safety model: the host attributes the project from **your session**
(never from the request), so you can only ever publish the project you
are working in. You cannot widen mounts, ports, or categories from in
here — that is by design; don't try to work around it with raw podman
(there is no podman in the forge) or port publishing.

Publishing is **local-only by default** (`*.localhost`, loopback). The
Wrangler profile runs `wrangler dev --local`; it never deploys, logs in, or
uses Cloudflare production bindings. Do not pass commands, paths, tokens,
ports, or remote flags to these tools: the host deliberately refuses them.
Public sharing via Cloudflare tunnels is a planned capability — when a
user asks to share publicly today, publish locally and tell them the
public-share flow is coming.

## Running a dev server in the forge (your own checks only)

You may run a framework's dev server or a test server in here to check
your own work — tests, `curl`, a headless browser — from **inside the
forge**, e.g. `curl -fsS http://127.0.0.1:5173/`. It gets no URL, and the
user cannot open it. When the user wants to see the project, publish it.

Hot-reload previews that the user can open (an explicit per-lane call that
routes a dev server you name) are planned (order 1665-8n8d); until then,
rebuild and `service_reload` to refresh what the user sees.

## Host names, when you mention one

A routed host is always `<service>.<project>.localhost`, service first:
`www.<project>.localhost` is a published preview of `<project>`. Never invent
one: give the user only the URL `publish_local` returned.

## Things you must NOT do

- **Never** hand the user a URL for a dev server you run in the forge,
  `http://localhost:<port>`, or a `*.localhost` name you made up. None of
  them reaches anything from the user's browser.
- **Never** publish container ports to the host with `-p <port>:<port>`
  or `--publish`. The Tillandsias router handles all host-side access.
- **Never** open external firewall ports, modify `/etc/hosts`, or ask
  the user to.

## Why this works

`*.localhost` resolves to the user's loopback (RFC 6761: Chromium, Firefox,
systemd-resolved). The router listens on the host's loopback and routes each
published service's exact host to that service's container on the enclave,
and nothing else: an unrouted host of a project answers 404 with the routes
that project does have.
