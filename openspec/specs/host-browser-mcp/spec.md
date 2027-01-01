# host-browser-mcp Specification

## Status

status: active

## Purpose
Define the host-resident MCP browser bridge that lets forge agents request
allowlisted project-local browser windows over the tray control socket. The
live implementation is the Rust `tillandsias-browser-mcp` crate plus the
forge-side `host-browser.sh` stdio bridge, and it exists to launch isolated
Chromium windows for mapped `<service>.<project>.localhost` routes.
## Requirements
### Requirement: Host MCP server exposes browser-control tools to forge agents
<!-- req-id: 6ee1bc5a -->

The tray application SHALL embed a host-resident MCP server
(`tillandsias-browser-mcp`) implemented as a Rust module that runs in the
tray process. The server SHALL speak MCP JSON-RPC 2.0 per the
`2025-06-18` protocol revision and SHALL respond to `initialize`,
`tools/list`, `tools/call`, `prompts/list`, `resources/list`,
`resources/templates/list`, and `notifications/initialized` methods.

The server SHALL declare a single MCP capability — `tools` — and SHALL
return exactly the eight v1 tools listed below from `tools/list`. Any
other MCP method SHALL be answered with JSON-RPC error
`-32601 Method not found` so the connecting agent does not stall waiting
for a reply.

The eight v1 tools are:

| Tool name | Inputs (JSON Schema sketch) | Output |
|---|---|---|
| `browser.open` | `{ url: string }` | `{ window_id: string }` |
| `browser.list_windows` | `{}` | `{ windows: [{ window_id, url, title }] }` |
| `browser.read_url` | `{ window_id: string }` | `{ url: string, title: string }` |
| `browser.screenshot` | `{ window_id: string, full_page?: boolean }` | `{ path: string, width: u32, height: u32, bytes: u64 }` |
| `browser.click` | `{ window_id: string, selector: string }` | `{ ok: boolean }` |
| `browser.type` | `{ window_id: string, selector: string, text: string }` | `{ ok: boolean }` |
| `browser.eval` | `{ window_id: string, expression: string }` | `{ result: any }` |
| `browser.close` | `{ window_id: string }` | `{ ok: boolean }` |

@trace spec:host-browser-mcp, spec:browser-isolation-tray-integration

#### Scenario: tools/list returns exactly the v1 surface

- **WHEN** an agent in a forge container sends `tools/list` to the MCP server
- **THEN** the response `result.tools` array contains exactly eight entries
- **AND** each entry's `name` field matches one of the eight v1 tool names
- **AND** each entry includes a non-empty `description` and a JSON-Schema
  `inputSchema`
- **AND** no other tools are advertised

#### Scenario: prompts/list and resources/list return empty arrays

- **WHEN** an agent sends `prompts/list` or `resources/list`
- **THEN** the server responds with `{ result: { prompts: [] } }` or
  `{ result: { resources: [] } }` respectively
- **AND** the response is delivered within 100 ms so the agent's UI does
  not stall (matches the existing `git-tools.sh` workaround)

#### Scenario: Unknown method returns -32601

- **WHEN** an agent sends an MCP method this server does not implement
- **THEN** the server replies with JSON-RPC error code `-32601`
- **AND** the error `message` field begins with `Method not found:`
- **AND** the connection remains open for further requests

### Requirement: MCP reaches this server over the per-lane tool socket
<!-- req-id: 0dcca596 -->

The browser tool family is served over the per-lane MCP socket, whose
contract — path shape, `0600` permissions, per-lane mount isolation,
listener-derived attribution, NDJSON framing, the 4 MiB per-line ceiling, and
one-request-in-flight ordering — is specified once in `mcp-tool-socket` and
SHALL NOT be restated here. The forge-side client is the raw stdio bridge
`images/default/config-overlay/mcp/host-browser.sh` (a `socat` relay to
`$TILLANDSIAS_CONTROL_SOCKET`); it performs no framing, no handshake, and
never names the project.

**Supersedes (order 505, commit `dd8fd63f`):** the earlier requirement that
MCP ride `ControlMessage::McpFrame` on the shared `tray-host-control-socket`
and that "no additional socket nodes are created". That design attributed
frames by reading the peer's `/proc` environ, which is forgeable. `McpFrame`
arriving on the shared control socket is now REFUSED with
`ErrorCode::Unsupported` naming the per-lane requirement — a live negative
that MUST keep refusing, not dead code to delete.

@trace spec:host-browser-mcp, spec:mcp-tool-socket

#### Scenario: Forge bridge relays NDJSON over the per-lane socket

- **WHEN** the forge-side bridge reads a JSON-RPC line from the agent's stdout
- **THEN** it writes that line verbatim to
  `/run/host/tillandsias-mcp/mcp.sock` (no envelope, no length prefix)
- **AND** the tray's per-lane listener dispatches it and writes the JSON-RPC
  response back as one line on the same connection

#### Scenario: Every agent harness hands the bridge its socket variable

- **WHEN** a forge agent harness starts the host-browser bridge as a stdio MCP
  server
- **THEN** the bridge's environment carries `TILLANDSIAS_CONTROL_SOCKET`
- **AND** a harness that filters the server environment forwards it
  explicitly: Codex starts stdio servers with only `HOME LANG PATH PWD SHLVL
  USER` (codex-cli 0.162.1, measured 2026-10-14), so its registration passes
  `--env TILLANDSIAS_CONTROL_SOCKET=<path>` (order 1667-jna9)
- **AND** Claude, OpenCode, Codex, and Antigravity each declare the bridge; a harness that
  drops it fails `scripts/lua/test-harness-host-browser-parity.lua`

#### Scenario: A frame on the shared control socket is refused

- **WHEN** a client sends `ControlMessage::McpFrame` on
  `$XDG_RUNTIME_DIR/tillandsias/control.sock`
- **THEN** the tray replies `Error { code: Unsupported }` whose message
  names the per-lane socket requirement
- **AND** no MCP tool is dispatched from that connection

### Requirement: Browser provider is bundled Chromium only
<!-- req-id: 9b03bb93 -->

`browser.open` SHALL launch ONLY the bundled Chromium binary provisioned
by `host-chromium-on-demand` at
`~/.cache/tillandsias/chromium/<version>/chrome` (or the macOS / Windows
equivalent path that capability defines). System Chrome, Safari,
Firefox, Edge, or any other host-installed browser SHALL NOT be used.

If the bundled-Chromium binary is missing or has not finished
downloading, `browser.open` SHALL return MCP tool error
`{ isError: true, content: [{ type: "text", text: "BROWSER_UNAVAILABLE: bundled chromium not yet downloaded" }] }`
without launching anything.

@trace spec:host-browser-mcp, spec:browser-isolation-tray-integration

#### Scenario: System Chrome is never invoked

- **WHEN** the user has Google Chrome installed at a system path AND
  `browser.open` is called
- **THEN** the `execve(2)` invoked by the tray spawns the binary at
  `~/.cache/tillandsias/chromium/<version>/chrome` (or platform
  equivalent), NOT the system Chrome
- **AND** the spawned process inherits a fresh ephemeral
  `--user-data-dir` so cookies / localStorage from the user's daily
  browser cannot leak into the launched window

#### Scenario: Bundled Chromium not yet downloaded returns BROWSER_UNAVAILABLE

- **WHEN** the bundled-Chromium binary path does not exist on disk
- **AND** an agent calls `browser.open`
- **THEN** the tool result has `isError: true` and contains the literal
  string `BROWSER_UNAVAILABLE`
- **AND** an accountability log entry records the failed launch with
  `category = "browser"`, `spec = "host-browser-mcp"`,
  `outcome = "browser-unavailable"`

### Requirement: Process-per-window with ephemeral profile
<!-- req-id: ef6ab932 -->

Each successful `browser.open(url)` call SHALL spawn a fresh Chromium
process with the following non-negotiable flags:

- `--app=<url>` — single-window app mode
- `--user-data-dir=<path under $XDG_RUNTIME_DIR/tillandsias/mcp/>` —
  ephemeral; deleted when the window closes
- `--incognito` — no persistent state
- `--no-first-run`
- `--no-default-browser-check`
- `--remote-debugging-port=<random ephemeral high port>` — bound to
  `127.0.0.1` only

The tray SHALL attach a CDP client over `ws://127.0.0.1:<port>/devtools/browser`
within 2 s of process spawn, capture the first target id, and register
the tuple `(window_id, pid, cdp_port, target_id)` in an in-process
`WindowRegistry`. The `window_id` SHALL be a fresh UUID v4 with the
prefix `win-`.

A single Chromium process SHALL host exactly one CDP target. The MCP
server SHALL NOT use `Target.createTarget` to multiplex multiple
windows into a single process.

@trace spec:host-browser-mcp

#### Scenario: Each open call spawns its own chromium process

- **WHEN** an agent calls `browser.open` twice for two different
  allowlisted URLs in the same project
- **THEN** the host has two distinct chromium PIDs running
- **AND** each PID has its own `--user-data-dir` under
  `$XDG_RUNTIME_DIR/tillandsias/mcp/`
- **AND** the two `--user-data-dir` paths have no shared files

#### Scenario: Ephemeral profile is deleted on window close

- **WHEN** an agent calls `browser.close(window_id)` OR the user closes
  the window manually OR the chromium process exits for any reason
- **THEN** the corresponding `--user-data-dir` directory is removed
  recursively within 5 s
- **AND** the entry is removed from the `WindowRegistry`
- **AND** an accountability log entry records the cleanup

### Requirement: Window survives MCP connection drop
<!-- req-id: f80f3b14 -->

A window opened by `browser.open` SHALL remain open and usable by the
user until any of (a) `browser.close(window_id)` is called, (b) the
user closes the window manually, (c) the tray process quits. A drop of
the originating MCP connection (forge container exit, control-socket
disconnect, agent crash) SHALL NOT terminate the window.

When the originating MCP session ends without an explicit close, the
`WindowRegistry` SHALL retain the entry so a later `browser.list_windows`
from the same project (rebound after reconnect) returns the window.

@trace spec:host-browser-mcp

#### Scenario: Agent disconnect leaves window open

- **WHEN** an agent calls `browser.open` for an allowed URL
- **AND** the forge container exits before calling `browser.close`
- **THEN** the chromium process is still running 30 s later
- **AND** the user can still interact with the window
- **AND** the `WindowRegistry` still contains the entry

#### Scenario: Tray Quit terminates all windows

- **WHEN** the user invokes the tray's Quit menu item
- **THEN** every chromium process spawned by the MCP is terminated
  before tray exit
- **AND** every ephemeral `--user-data-dir` is removed
- **AND** an accountability log entry records each window teardown

### Requirement: URL allowlist denies opencode-self and non-project hosts
<!-- req-id: 60abc9f2 -->

`browser.open(url)` SHALL parse `url` using `url::Url` and SHALL accept
the request iff ALL of the following are true:

1. Scheme is exactly `http` or `https`.
2. Host is a domain name (not an IPv4 / IPv6 literal, not bare
   `localhost`).
3. Host ends in `.<project>.localhost` where `<project>` matches the
   forge container's project label exactly (the label is bound to the
   MCP session per the peer-credential authorisation requirement
   below — the agent does NOT supply it).
4. The host's left-most label is NOT `opencode` (the agent's own UI
   per the proposal's critical rule).
5. The URL contains no userinfo segment (`user:pass@` form).
6. The URL does not require a literal service port; the project-local
   hostname mapping handles routing and the browser launch should use
   the hostname form directly.

Any URL failing any rule SHALL be rejected with a tool result of
`{ isError: true, content: [{ type: "text", text: "URL_NOT_ALLOWED: <reason>" }] }`
where `<reason>` names which rule failed. The chromium process SHALL
NOT be spawned. An accountability log entry SHALL record the rejection
with the failing rule and the project label.

@trace spec:host-browser-mcp, spec:browser-isolation-tray-integration

#### Scenario: opencode.<project>.localhost is rejected

- **WHEN** an agent in project `acme` calls
  `browser.open({ url: "http://opencode.acme.localhost/" })`
- **THEN** the tool result is `isError: true` containing
  `URL_NOT_ALLOWED`
- **AND** the rejection reason names the `opencode-self` rule
- **AND** no chromium process is spawned

#### Scenario: Cross-project host is rejected

- **WHEN** an agent bound to project `acme` calls
  `browser.open({ url: "http://web.beta.localhost/" })`
- **THEN** the tool result is `isError: true` containing
  `URL_NOT_ALLOWED`
- **AND** the rejection reason names the project-suffix mismatch
- **AND** no chromium process is spawned

#### Scenario: Loopback IP literal is rejected

- **WHEN** an agent calls
  `browser.open({ url: "http://127.0.0.1/" })` or
  `browser.open({ url: "http://[::1]/" })`
- **THEN** the tool result is `isError: true` containing
  `URL_NOT_ALLOWED`
- **AND** no chromium process is spawned

#### Scenario: Allowlisted sibling service opens normally

- **WHEN** an agent in project `acme` calls
  `browser.open({ url: "http://web.acme.localhost/" })`
- **THEN** the tool result is `{ window_id: "win-<uuid>" }` (no
  `isError`)
- **AND** a chromium process spawns with `--app=http://web.acme.localhost/`
- **AND** the `WindowRegistry` contains the new entry

#### Scenario: Project observatorium URL is allowed

- **WHEN** an agent in project `acme` calls
  `browser.open({ url: "http://observatorium.acme.localhost/observatorium/" })`
- **THEN** the tool result is allowed
- **AND** the URL does not require a service-port suffix
- **AND** the browser launcher treats `observatorium` as a sibling project service

#### Scenario: Canonical Tillandsias observatorium URL remains allowed

- **WHEN** an agent calls `browser.open({ url: "https://observatorium.tillandsias.localhost" })`
- **THEN** the tool result is allowed
- **AND** the URL does not require a service-port suffix
- **AND** the browser launcher can treat the hostname as the legacy canonical observatorium entrypoint

#### Scenario: URL with userinfo is rejected

- **WHEN** an agent calls
  `browser.open({ url: "http://user:pass@web.acme.localhost/" })`
- **THEN** the tool result is `isError: true` containing
  `URL_NOT_ALLOWED`
- **AND** the rejection reason names the `userinfo` rule

### Requirement: Authorisation by Unix-socket peer credential
<!-- req-id: db7f510c -->

The tray SHALL authorise every MCP session by Unix-socket peer
credential at first-`McpFrame` time. When a forge container connects to
the control socket and sends its first `McpFrame`, the tray SHALL look
up the connecting peer's PID via `SO_PEERCRED` (Linux) or the
platform-equivalent peer-credential API.
The PID SHALL be matched against the tray's
`PeerPid → ProjectLabel` table populated at forge spawn time. If the
PID is not found in the table, the connection SHALL be closed
immediately with `Error { code: UnauthorisedPeer }` and an
accountability log entry recording the rejection.

The MCP session's bound project label SHALL be the value resolved from
the table. The agent SHALL NOT supply the project label in any tool
input; the URL allowlist requirement above MUST consult only the
peer-derived label.

`SO_PEERCRED` returns a snapshot at `connect(2)` time; PID reuse is
considered out of scope (requires same-UID attacker who already has
host access).

`TODO: verify` Windows Named Pipe peer-credential semantics
(`GetNamedPipeClientProcessId` and the trust model around it) — flagged
under Open Question Q-OPEN-3 in `design.md`.

@trace spec:host-browser-mcp, spec:tray-host-control-socket

#### Scenario: Peer-PID maps to project label

- **WHEN** the tray spawns forge container `acme-aeranthos` with
  PID 1234
- **AND** the forge stub from inside that container connects to the
  control socket
- **THEN** `SO_PEERCRED` returns PID 1234
- **AND** the `PeerPid → ProjectLabel` table maps 1234 to `acme`
- **AND** the MCP session's bound project label is `acme`
- **AND** subsequent `browser.open` allowlist checks use `acme`

#### Scenario: Unknown peer PID is rejected

- **WHEN** an arbitrary process on the same UID connects to the control
  socket and sends an `McpFrame`
- **AND** its PID is not present in the tray's spawn table
- **THEN** the tray sends `Error { code: UnauthorisedPeer }`
- **AND** closes the connection
- **AND** logs the rejection with `category = "browser-mcp"`,
  `outcome = "unauthorised-peer"`,
  `peer_pid = <pid>`

### Requirement: Per-(project,host) debounce on browser.open
<!-- req-id: 16e408a7 -->

The MCP server SHALL maintain an in-memory `(project_label, host) →
Instant` table of the last successful `browser.open` per
`(project, host)` tuple. If a fresh `browser.open` arrives for the same
tuple within 1000 ms of the previous successful open, the server SHALL
return the existing `window_id` without spawning a second chromium
process: `{ window_id: <existing>, debounced: true }`.

Debounce SHALL key on `(project, host)` only — path and query SHALL NOT
participate, so an agent looping retries on the same host gets a
stable window. The 1000 ms window matches the proposal's debounce
note.

@trace spec:host-browser-mcp

#### Scenario: Rapid duplicate open returns existing window

- **WHEN** an agent calls `browser.open({ url: "http://web.acme.localhost/foo" })`
  at t=0 and the call succeeds with `window_id = win-A`
- **AND** the agent calls `browser.open({ url: "http://web.acme.localhost/bar" })`
  at t=200 ms (different path, same host)
- **THEN** the second call returns
  `{ window_id: "win-A", debounced: true }`
- **AND** no second chromium process is spawned
- **AND** an accountability log entry records the debounce

#### Scenario: Open after debounce window spawns new window

- **WHEN** an agent's first `browser.open` for `(acme, web.acme.localhost)`
  succeeded 1500 ms ago
- **AND** the agent calls `browser.open` for the same host again
- **THEN** a fresh chromium process is spawned
- **AND** a new `window_id` is returned
- **AND** the `WindowRegistry` now has two entries for the host

### Requirement: browser.eval is disabled by default in v1
<!-- req-id: 3c6ba78b -->

In the v1 release, `browser.eval` SHALL appear in `tools/list` but
every `tools/call` invocation SHALL return
`{ isError: true, content: [{ type: "text", text: "EVAL_DISABLED: browser.eval is disabled in v1; see follow-up change" }] }`.
The expression SHALL NOT be sent to CDP.

A follow-up change (tracked under Open Question Q-OPEN-1 in
`design.md`) SHALL introduce a per-project opt-in mechanism. Until that
change ships, no UX surface SHALL be added — per the project's
"no unauthorised UX" rule.

@trace spec:host-browser-mcp

#### Scenario: browser.eval call returns EVAL_DISABLED

- **WHEN** an agent calls
  `browser.eval({ window_id: "win-A", expression: "1+1" })`
- **THEN** the tool result is `isError: true` containing
  `EVAL_DISABLED`
- **AND** no CDP `Runtime.evaluate` call is sent

#### Scenario: browser.eval is still listed for discoverability

- **WHEN** an agent calls `tools/list`
- **THEN** the result includes a `browser.eval` entry with its
  description noting it is currently disabled

### Requirement: CDP method usage is pinned to stable 1.3 and the bundled-Chromium version
<!-- req-id: 46cc64c6 -->

The MCP server's CDP client SHALL use ONLY methods available in CDP
stable channel 1.3 and SHALL pin the exact wire shape (parameter set,
field names) per the bundled-Chromium version shipped by
`host-chromium-on-demand`. The methods used by v1 are:

- `Target.getTargets`, `Target.attachToTarget` — discover and attach to
  the window's target
- `Page.navigate` — used internally by `browser.open` ordering when
  the cookie-injection sibling capability runs
- `Page.getNavigationHistory` — backs `browser.read_url`
- `Page.captureScreenshot` — backs `browser.screenshot`
- `Runtime.evaluate` — backs `browser.click` (synthetic click via
  `element.click()`), `browser.type` (sets `value` + dispatches
  `input` event), and (when later enabled) `browser.eval`

A Chromium version bump in `host-chromium-on-demand` SHALL trigger a
refresh of the `cheatsheets/web/cdp.md` pinned method matrix and a
re-run of the integration test suite before the new image ships.

@trace spec:host-browser-mcp

#### Scenario: CDP method matrix is verifiable against upstream docs

- **WHEN** the v1 implementation is reviewed against
  `https://chromedevtools.github.io/devtools-protocol/1-3/`
- **THEN** every CDP method named above is present in the stable 1.3
  domain index
- **AND** the parameter shapes used in the implementation match the
  stable 1.3 schema

### Requirement: Per-call accountability log with redacted payloads
<!-- req-id: 480392c6 -->

Every `tools/call` invocation SHALL emit exactly one accountability log
entry at level `info` with the following fields:

- `category = "browser-mcp"`
- `spec = "host-browser-mcp"`
- `cheatsheet = "web/cdp.md"` (or `web/mcp.md` for transport-layer
  events)
- `tool = "<tool name>"`
- `project = "<peer-derived project label>"`
- `outcome = "ok" | "denied" | "error" | "debounced"`
- `window_id = "<id or null>"`
- For `browser.open`: `host = "<hostname>"` (no path, no query)
- For `browser.eval`: `expression_sha256 = "<hex>"` instead of the
  expression
- For `browser.type`: `selector = "<selector>"` and
  `text_len = <usize>` instead of the text

Payload values that could carry secrets (`browser.eval` expression,
`browser.type` text, `browser.screenshot` PNG bytes) SHALL NEVER appear
in any log entry — they are hashed, length-truncated, or omitted per
the rules above.

@trace spec:host-browser-mcp, spec:logging-accountability

#### Scenario: browser.open log entry contains host but not query

- **WHEN** an agent calls
  `browser.open({ url: "http://web.acme.localhost/foo?secret=xyz" })`
- **THEN** the audit log line contains `host = "web.acme.localhost"`
- **AND** does NOT contain the substring `secret=xyz`
- **AND** does NOT contain the path `/foo`

#### Scenario: browser.type log redacts text content

- **WHEN** an agent calls
  `browser.type({ window_id, selector: "#password", text: "hunter2" })`
- **THEN** the audit log line contains `selector = "#password"` and
  `text_len = 7`
- **AND** does NOT contain the substring `hunter2`

### Requirement: Per-message size cap and DoS protection
<!-- req-id: 735d5c07 -->

The `McpFrame` envelope payload SHALL be capped at 4 MiB
(`4 * 1024 * 1024` bytes). A frame larger than the cap SHALL be
rejected with `Error { code: PayloadTooLarge }` on the control socket
and SHALL close the connection. The cap is sized to comfortably hold a
2 MiB base64-encoded full-page screenshot plus JSON-RPC envelope
overhead.

The MCP server SHALL enforce a per-session in-flight tool-call budget
of 16 concurrent calls; the 17th `tools/call` SHALL be rejected with a
JSON-RPC error until at least one of the 16 completes.

`TODO: verify` whether `tray-host-control-socket`'s existing 64 KiB
per-message cap subsumes or conflicts with this 4 MiB cap. If it
conflicts, this spec's cap MUST win for `McpFrame` (only) via a
per-variant override; if the existing cap already permits 4 MiB for
`McpFrame`-tagged frames, no change is needed. Flagged under design.md
risk note.

@trace spec:host-browser-mcp, spec:tray-host-control-socket

#### Scenario: Oversized McpFrame closes the connection

- **WHEN** a forge stub sends an `McpFrame` whose payload exceeds 4 MiB
- **THEN** the tray sends `Error { code: PayloadTooLarge }`
- **AND** closes the control-socket connection
- **AND** all `WindowRegistry` entries for that session are retained
  (windows survive — see window-survival requirement)

#### Scenario: Concurrent-call cap rejects 17th in-flight call

- **WHEN** 16 `tools/call` invocations are already in flight on a
  single MCP session
- **AND** a 17th `tools/call` arrives
- **THEN** the server replies with JSON-RPC error
  `-32000 ConcurrentCallLimit`
- **AND** the 16 in-flight calls continue to completion unaffected


### Requirement: A successful tool call returns its payload as MCP content
<!-- req-id: 37592e2e -->

Every successful `tools/call` on the lane socket, whether a browser tool (`browser.*`) or a service tool (`publish_local`, `service_status`, `service_stop`, `service_reload`), SHALL return an MCP `CallToolResult`: a `content` array whose first item is `{type: "text", text: <the payload as JSON>}`, plus `structuredContent: <the payload>` when the payload is an object. A bare payload SHALL NOT be returned, because MCP clients render only `content` and `structuredContent`. A bare payload therefore reaches the agent empty; the 2026-10-14 field report (order 1696-gz2y) lost every window_id that way while the wrapped errors arrived intact.

#### Scenario: a successful list_windows is readable by a client

- **WHEN** a lane calls `browser.list_windows` and it succeeds
- **THEN** `result.content[0].text` parses to the same object as `result.structuredContent`, which carries `windows`
- **AND** `result.isError` is not true

### Requirement: Development windows bypass service workers unless the lane keeps them
<!-- req-id: 1d51dd06 -->

A `browser.open{dev:true}` window SHALL set
`Network.setBypassServiceWorker{bypass:true}` on every page it attaches,
after `Network.enable`, so a reload always reaches the preview and a
stopped preview shows as down, never as a build the service worker cached
(order 1725-5uue). `keep_service_worker:true` SHALL leave service workers
active, enable the `ServiceWorker` domain instead, and name the registered
worker scripts in the reply, waiting a bounded time for the first one. The
`browser.open` reply SHALL carry `service_workers.mode`: `bypassed`,
`kept` (with `registered`), or `active` for a window outside development
mode, which this requirement leaves unchanged. Both methods are
experimental CDP, pinned to the bundled Chromium like the emulation
commands.

@trace spec:host-browser-mcp

#### Scenario: A dev window bypasses service workers by default

- **WHEN** an agent opens a dev window without `keep_service_worker`
- **THEN** every page gets `Network.setBypassServiceWorker{bypass:true}`
  after `Network.enable`
- **AND** the reply says `service_workers.mode: bypassed`

#### Scenario: A kept service worker is named

- **WHEN** an agent opens a dev window with `keep_service_worker:true`
- **THEN** no page bypasses service workers
- **AND** the reply says `service_workers.mode: kept` and lists the
  registered worker scripts

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:host-browser-mcp-shape`

Gating points:
- MCP server responds to `initialize` with proper protocol version
- `tools/list` returns exactly eight tools with correct names and JSON schemas
- `prompts/list` and `resources/list` return empty arrays within 100ms
- Unknown MCP methods return JSON-RPC error `-32601 Method not found`
- `images/default/config-overlay/opencode/config.json` still points the forge
  MCP runtime at `/home/forge/.config-overlay/mcp/host-browser.sh`
- `images/default/entrypoint-forge-opencode-web.sh` remains free of a legacy
  in-container MCP daemon; the configured `host-browser.sh` bridge is invoked
  on demand by the MCP runtime
- `browser.open` with valid URL returns a `window_id`
- `browser.screenshot` saves a PNG in the calling lane's project cache and returns
  its path, width, height and bytes, never the picture itself (order 2065-9hfj)
- `browser.click` and `browser.type` modify DOM and return `{ ok: boolean }`
- Concurrent call limit enforces at 16 in-flight calls, returns `-32000 ConcurrentCallLimit`
- Closed windows cannot be screenshotted or manipulated (return error)

## Sources of Truth

- `openspec/specs/browser-isolation-tray-integration/spec.md` — Tray-driven browser launch contract
- `openspec/specs/host-chromium-on-demand/spec.md` — Bundled Chromium download and launch contract
- `openspec/specs/tray-host-control-socket/spec.md` — Host control socket transport and framing
- `cheatsheets/runtime/chromium-isolation.md` — Chromium isolation reference and patterns
- `cheatsheets/web/cdp.md` — CDP reference and patterns
- `cheatsheets/web/mcp.md` — MCP transport and JSON-RPC conventions

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:host-browser-mcp" src-tauri/ scripts/ crates/ images/ --include="*.rs" --include="*.sh"
```
