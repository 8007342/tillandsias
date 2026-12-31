# mcp-tool-socket Specification

## Status

status: active

## Purpose
Define the per-lane Unix-domain socket that carries MCP JSON-RPC between a
forge lane and the host tray, and the attribution model that makes a request
answerable *on behalf of a specific project*.

This surface is shared: it serves the host-services tool family
(`publish_local` / `service_status` / `service_stop`) and the browser family
(`browser.*`, see `host-browser-mcp`). It exists as its own spec because it
is the socket and its guarantees — not any one tool family — that the code in
`crates/tillandsias-headless/src/tray/mod.rs` traces
(`@trace spec:mcp-tool-socket`), and because its security properties
(attribution, isolation, permissions) are the ones an auditor needs to read
in one place.

Historical note: order 505 replaced an earlier design in which MCP rode
`ControlMessage::McpFrame` on the shared postcard control socket, attributing
frames by reading the peer process's `/proc` environ. That attribution is
forgeable. The supersession record lives in `host-browser-mcp`, which is where
the retired requirement was written.

## Requirements

### Requirement: Each lane is served by its own socket
<!-- req-id: b82998a6 -->

The tray SHALL create one socket per lane at
`$XDG_RUNTIME_DIR/tillandsias/mcp/<project>-<instance>/mcp.sock` and bind-mount
that lane's directory — and only that directory — into the lane's container at
`/run/host/tillandsias-mcp`, exporting
`TILLANDSIAS_CONTROL_SOCKET=/run/host/tillandsias-mcp/mcp.sock`.

The socket SHALL be created mode `0600` and its parent directory mode `0700`.

@trace spec:mcp-tool-socket

#### Scenario: One lane cannot reach another lane's socket

- **WHEN** two lanes of the same or different projects are running
- **THEN** each lane's container sees only its own lane directory at
  `/run/host/tillandsias-mcp`
- **AND** neither lane's socket node is reachable from the other's mount
  namespace

#### Scenario: Socket permissions are owner-only

- **WHEN** the tray starts a lane listener
- **THEN** the socket node is mode `0600` and its parent directory `0700`

### Requirement: Attribution is derived from the accepting listener
<!-- req-id: 4e8be766 -->

The project (and instance) a request acts on SHALL be derived from WHICH
LISTENER accepted the connection. The tray SHALL NOT read the project from
the request body, from the peer process's environment, or from any other
peer-supplied source.

A connection that cannot be attributed SHALL receive exactly one JSON-RPC
error (`-32000`) naming the attribution requirement, after which the
connection SHALL be closed — deny loudly, then fail closed.

A project label that is not in the host's known project set SHALL be refused
the same way. The known set is the cloud project labels last confirmed by a
successful fetch plus the cloud lanes this process launched; it SHALL NOT be
read from a scan of `~/src` (or `TILLANDSIAS_HOST_PROJECT_ROOT`) and no host
path is ever bound into it, because positional host-path launches are retired
(776-jcf3, operator 2026-10-24). At
startup the tray binds only the `default` lane's socket; a launched lane binds
its own. Labels SHALL be compared by EQUALITY, never sanitized into validity.

@trace spec:mcp-tool-socket, spec:tray-host-control-socket

`browser.open` with no `device` SHALL emulate desktop. The lane SHALL NOT
read a host checkout's `.tillandsias/config.toml` for a `[browser] device`
default (776-jcf3): a cloud project's config exists only inside its ephemeral
forge, which is where a device would have to be named.

#### Scenario: A directory under ~/src is not a known project

- **WHEN** `~/src/foo` exists, no lane was launched for `foo`, and `foo` is not a confirmed cloud label
- **THEN** a connection attributed to `foo` is refused with `-32000`
- **AND** the tray binds no socket for `foo` at startup

#### Scenario: An unattributable peer is denied and closed

- **WHEN** a connection arrives that the tray cannot attribute to a lane
- **THEN** the tray writes one `-32000` error naming listener attribution
- **AND** closes the connection without dispatching any tool

#### Scenario: A forged environment does not change attribution

- **WHEN** the peer process's environment claims a different project
- **THEN** the tray still serves the project the accepting listener owns

### Requirement: NDJSON framing with a bounded per-line payload
<!-- req-id: 0b23150d -->

The wire format SHALL be newline-delimited JSON: exactly one JSON-RPC object
per line in each direction, with no envelope and no length prefix.

Each line SHALL be at most `MAX_MCP_FRAME_BYTES` (4 MiB) — the same ceiling
the retired `McpFrame` transport carried, because the ceiling is a property
of what MCP payloads contain (screenshots, large tool results) rather than of
which transport carries them.

The inbound limit SHALL be applied to the READ, not measured after a line has
been accumulated: measuring afterwards would let a peer allocate without
bound, which is what the ceiling exists to prevent.

An oversized inbound line SHALL be refused with `-32000 RequestTooLarge` and
the stream SHALL resync at the next newline, leaving the connection usable. An
oversized outbound response SHALL be replaced by `-32000 ResponseTooLarge`
carrying the originating request's `id`.

@trace spec:mcp-tool-socket, spec:host-browser-mcp

#### Scenario: An oversized line is refused and the stream resyncs

- **WHEN** a peer writes a line longer than the ceiling
- **THEN** the tray replies `-32000` with a message beginning
  `RequestTooLarge:`
- **AND** the next well-formed request on that connection is served normally

#### Scenario: An oversized response is replaced, not truncated

- **WHEN** a tool produces a result whose line would exceed the ceiling
- **THEN** the client receives `-32000 ResponseTooLarge` carrying the
  request's `id`
- **AND** the oversized payload is not written

### Requirement: One request in flight per connection
<!-- req-id: d492651f -->

The lane transport SHALL read one line, serve it to completion, and only then
read the next. Responses therefore return in request order even when a client
pipelines requests.

There SHALL NOT be a concurrent-call limit on this surface while the
transport is sequential: a limit that cannot bind reads as protection while
providing none (order 779-dqsv removed exactly such a limit). A transport
that pipelines requests SHALL introduce its limit in the transport itself,
where it can bind, and SHALL pin it with a test that observes a rejection.

@trace spec:mcp-tool-socket

#### Scenario: Pipelined requests are answered in order

- **WHEN** a client writes several requests without reading replies
- **THEN** the tray answers them one per line in the order received

### Requirement: The socket carries both host-services and browser tools
<!-- req-id: 046e350e -->

`tools/list` on this socket SHALL advertise the host-services family
(`preview.publish`, `preview.status`, `preview.stop`) together with the browser
family defined by `host-browser-mcp`, and `tools/call` SHALL dispatch each to
its owning implementation. The advertised set SHALL be derived from the
implementations themselves, so that what is advertised is what is dispatched.

Every agent carries the list in its first turn, so by default it SHALL hold
short descriptions (leading whole sentences, ending in `[more]` when cut), with
every tool and argument name kept and no deprecated alias. The whole text SHALL
stay reachable: `tillandsias.index` with `tool` returns one tool's descriptor,
and `tools/list` with `{"full": true}` returns the whole list and the aliases.

Tool-level denials MAY use either JSON-RPC errors or the MCP
`result.isError` convention, per the owning family; a denial SHALL always
name its reason.

@trace spec:mcp-tool-socket, spec:host-browser-mcp

#### Scenario: An unknown tool is refused without closing the connection

- **WHEN** a client calls a tool name neither family implements
- **THEN** the tray replies `-32601` naming the unknown tool
- **AND** the connection remains open for further requests

### Requirement: Read-only Cloudflare tools hold the sign-in on the host
<!-- req-id: 5a1fe1ad -->

The socket SHALL also carry the `cloudflare.*` family (order 1772-irs3,
operator-approved 2026-10-17): `cloudflare.scope_probe` first, then one tool
per allowlisted Cloudflare API read (accounts, zones, Workers scripts and
their settings and deployments, Workers Builds triggers, builds and build
logs, Pages projects and deployments). The process that serves the socket
SHALL read the Vault-stored Cloudflare sign-in itself, refresh it when due,
and send the request; the forge SHALL only name a tool and its ids.

- Every tool SHALL be one fixed GET path template. No tool SHALL take a
  method, path or URL, and any method other than GET SHALL be refused before
  anything is sent.
- The account SHALL be the one stored with the sign-in (or the only one
  Cloudflare lists); a call naming another account SHALL be refused
  `refused:cloudflare-mcp:account-not-bound`.
- A read Cloudflare refuses for lack of a scope SHALL be refused
  `refused:cloudflare-mcp:scope-missing:<scope>` with the remedy.
- The access and refresh tokens SHALL appear in no tool result, log line or
  error, and an error SHALL never quote Cloudflare's message text.

- Every request to Cloudflare SHALL pass one host-side gate (order 3124-ys7n) that
  counts it for the lane's project, keeps this host under 80 percent of
  Cloudflare's limit, shares that between projects only when several call and
  the total is no longer calm, and holds every lane back after a 429.
- The gate SHALL repeat a read only for a 429, a 500, 502, 503 or 504, or a lost
  connection, SHALL honour `Retry-After`, and SHALL bound the waiting inside one
  tool call. A count that cannot be read SHALL NOT block a read.
- A refusal SHALL keep its `refused:cloudflare-mcp:<reason>` first line, SHALL
  add one `next:` line saying what the agent does now, and SHALL carry the same
  facts in the error's `data` (`state`, `resource`, `retry_after_s`, `instead`).

@trace spec:mcp-tool-socket, order:1772-irs3, order:3124-ys7n

#### Scenario: A forge cannot write to the account

- **WHEN** a client asks for a non-GET, a path, or an unlisted tool
- **THEN** the call is refused with a named reason
- **AND** no request reaches Cloudflare

#### Scenario: Cloudflare is busy

- **WHEN** Cloudflare answers 429 with a wait longer than one tool call allows
- **THEN** the refusal says `throttled` and after how many seconds to ask again
- **AND** another project's call before then is refused without a request

#### Scenario: The token never reaches the forge

- **WHEN** Cloudflare's answer, a 401, a transport error or a malformed body
  carries the token's text
- **THEN** the tool's result or error shows `<redacted>` in its place

### Requirement: cloud.usage reports used vs free-tier cap per provider, read-only
<!-- req-id: e8246f2b -->

The socket SHALL also carry `cloud.usage` beside the `cloudflare.*` family
(order 1966-47vt), under the same rules: the serving process reads the
Vault-stored Cloudflare sign-in and the Tillandsias GitHub App token itself,
sends only fixed GET paths, and no token appears in a result, log line or
error. `tillandsias --cloud-usage` prints the same result on the host.

- Arguments SHALL be only `provider` (github|cloudflare), `year`, `month`.
- Each metric SHALL carry provider, metric, used, cap, unit, period, source
  (the API paths read) and as_of: Cloudflare `workers_builds_minutes` (builds
  summed over the calendar month, cap 3000, concurrent_cap 1); GitHub
  `actions_cache_bytes` per repo (cap 10 GiB), `actions_run_minutes` per repo
  (public repos: cap null), `billing_usage`.
- A 403 or 404 SHALL be reported on that metric as
  `unavailable: permission-missing:<provider>:<permission>` naming the
  documented permission for the path, never a zero; the other metrics fill.

@trace spec:mcp-tool-socket, order:1966-47vt

#### Scenario: A missing grant is named, not zeroed

- **WHEN** GitHub answers 403 on the billing usage path
- **THEN** `billing_usage` is `unavailable: permission-missing:github:Plan: Read` with used null
- **AND** the cache and run metrics still report numbers

### Requirement: r2.* is a project's own file storage, bounded before it is billed
<!-- req-id: 3124f7a1 -->

The socket SHALL carry `r2.usage`, `r2.list`, `r2.get`, `r2.put`, `r2.pin`,
`r2.unpin` and `r2.delete` (order 3124-twya), listed only for a project the
operator opened in `r2.toml` on this computer.

- The host SHALL take the project from the lane's socket and the bucket from
  `r2.toml`. A call naming a project, bucket or account SHALL be refused.
- The host SHALL sign requests itself with a key read from the vault. The key
  SHALL appear in no result, error or log line, and never enter a forge.
- `r2.put` SHALL reserve its size and its request in the host's ledger before
  anything is sent, and SHALL be refused, with nothing sent, while the
  account's use cannot be read or when a project or account limit would be
  passed. A reservation SHALL be settled by what storage says it holds, never by
  time alone. A ledger that cannot be read SHALL stop every call.
- An existing name SHALL never be replaced; the same content again answers
  `already stored`.
- A file SHALL be pinned only when storage itself keeps its sha256.
- `r2.delete` SHALL refuse a pinned file, a file the project's `state/pins.json`
  lists, and names under `state/`. It SHALL delete nothing when `state/pins.json`
  or `state/operator-notes.jsonl` is missing, unreadable, or when a note needs a
  higher `pins_seq` than the pins file has.
- Every refusal SHALL carry what was used and the limit where known, when to
  ask again, and one sentence saying what to do next.

@trace spec:mcp-tool-socket, order:3124-twya

#### Scenario: Two uploads that fit alone but not together

- **WHEN** two lanes upload at once and only one file fits the limit
- **THEN** one is stored and the other is refused with the use and the limit

#### Scenario: Use cannot be read

- **WHEN** the sign-in lacks the permission to read the account's use
- **THEN** `r2.put` is refused, the refusal names the permission, and nothing is sent

#### Scenario: An upload's answer is lost

- **WHEN** storage kept the file but its answer never arrived
- **THEN** the host asks storage, and the file is counted once and reported stored

### Requirement: r2.evict lists what would go and deletes nothing
<!-- req-id: 3125f7a2 -->

`r2.evict` (order 3125-h3c3) SHALL take no argument and return a list. No call
SHALL make it delete.

- The rules SHALL be read from `.tillandsias/r2-policy.toml` on the project's
  default branch in its git mirror, never from a forge's working copy.
- It SHALL never list a pinned or approved file, one of the newest `keep_newest`
  of its group, one younger than `min_age_days` (30 without a value), one with
  an unreadable date, one no rule is about, or a name under `state/`.
- It SHALL list the oldest first, and only until `free_down_to_gb` is reached.
- It SHALL refuse to list anything when the approvals cannot be trusted, or when
  an approved file is not stored with the approved content.

@trace spec:mcp-tool-socket, order:3125-h3c3

#### Scenario: A trial list

- **WHEN** an agent calls `r2.evict` for a project with rules
- **THEN** it gets the files the rules would let go, their sizes, and why the
  others stay
- **AND** every file is still stored
