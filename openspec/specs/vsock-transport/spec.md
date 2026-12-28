<!-- @trace spec:vsock-transport -->
# vsock-transport Specification

## Status

active
phase: 2

## Purpose

Extend `tillandsias-control-wire` with a virtio-vsock transport so the
Windows and macOS host-side trays can talk to the in-VM
`tillandsias-headless` process. Today the control wire only listens on a Unix
domain socket at `$XDG_RUNTIME_DIR/tillandsias/control.sock`; that path is
Linux-only and does not survive an OS-VM boundary. vsock is the
host↔guest IPC primitive that works on both WSL2 (Hyper-V vsock) and macOS
Virtualization.framework (virtio-vsock).

The wire protocol — postcard envelope, 4-byte big-endian length prefix,
`WIRE_VERSION`, `MAX_MESSAGE_BYTES`, `MAX_MCP_FRAME_BYTES`, `Hello` /
`HelloAck` handshake — is unchanged. Only the listener and connector
plumbing is new.

This spec is part of the Windows + macOS host-shell design wave. See plan:
`/home/tlatoani/.claude/plans/stateless-riding-newt.md`.

Cross-references:
- `host-shell-architecture` — the consumer of this transport.
- `vm-idiomatic-layer` — the abstraction that sets up the VM's vsock device.
- `windows-native-tray`, `macos-native-tray` — the binaries that use the transport.

## Requirements

### Requirement: CID allocation contract
<!-- req-id: 242a09ed -->
- **ID**: vsock-transport.cid.host-and-guest-allocation@v1
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [vsock-transport.invariant.host-cid-is-2, vsock-transport.invariant.guest-cid-is-stable-per-boot]

The host SHALL connect using CID `VMADDR_CID_HOST = 2` (the standard
host-side CID across both WSL2 and VZ). The in-VM headless SHALL listen on
CID `VMADDR_CID_ANY = -1` (binds on any local CID). The guest's own CID is
allocated by the hypervisor and is negotiable per backend:
- WSL2: the distro's CID is assigned by Hyper-V on boot; the host
  enumerates active distros via `hcsdiag list` (or the `tillandsias-vm-layer`
  WSL backend) and picks the CID for the `tillandsias` distro.
- VZ: the host SHALL set the guest's CID explicitly when constructing
  `VZVirtioSocketDeviceConfiguration` and SHALL reuse the same value across
  start/stop cycles for the lifetime of the host process.

@trace spec:vsock-transport

#### Scenario: Host connects from CID 2
- **WHEN** the host shell opens a vsock connection
- **THEN** the local address SHALL be `(cid=2, port=<ephemeral>)`
- **AND** the remote address SHALL be `(cid=<vm-cid>, port=42420)`

#### Scenario: Guest listens on VMADDR_CID_ANY
- **WHEN** the in-VM headless starts with `--listen-vsock 42420`
- **THEN** it SHALL call `bind` on a vsock socket with `sa_family = AF_VSOCK, svm_cid = VMADDR_CID_ANY, svm_port = 42420`
- **AND** it SHALL accept connections from any CID
- **AND** transport-level accept carries no authorization (order 137): when
  the secure control wire is required (`TILLANDSIAS_SECURE_CONTROL_WIRE=on`
  — the opt-in state until order 145's atomic cutover flips the default,
  which is a sanctioned transition, not a violation of this spec), no
  control envelope SHALL be served before the version-bound secure-channel
  handshake completes (see spec:host-guest-transport)

#### Scenario: Unauthenticated peer is rejected
- **WHEN** the secure control wire is required and a peer's connection fails
  the version-bound secure-channel handshake (plaintext client, forged or
  absent PSK, mismatched version — spec:host-guest-transport)
- **THEN** the responder SHALL NOT send `HelloAck` and SHALL NOT serve any
  control message on that connection
- **AND** it SHALL send a single plaintext `Error` envelope with code
  `Unauthorized` naming the secure-channel requirement (best-effort and
  time-bounded, so a peer that never reads cannot pin the handler) and then
  close the connection (fail-closed)

#### Scenario: VZ guest CID is stable across restarts
- **WHEN** the macOS host stops and restarts the VM via `VmRuntime::stop` then `start`
- **THEN** the new VM SHALL be constructed with the same `cid` value that was used in the previous start
- **AND** the host shell SHALL connect to the same `(vm-cid, 42420)` tuple without rediscovery

### Requirement: Stable port `42420`
<!-- req-id: 96270ad2 -->
- **ID**: vsock-transport.port.stable-control-wire-port@v1
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [vsock-transport.invariant.port-constant-defined-in-control-wire]

The control wire SHALL use vsock port `42420` for the primary control
channel. The port number SHALL be exported as `pub const
CONTROL_WIRE_VSOCK_PORT: u32 = 42420;` from
`tillandsias-control-wire::transport`. Future additional vsock ports MAY be
allocated for log forwarding or MCP framing, but they SHALL also be exported
as named constants.

@trace spec:vsock-transport

#### Scenario: Port constant is the single source of truth
- **WHEN** the host shell and the in-VM headless are both updated to use a new port
- **THEN** only the constant in `tillandsias-control-wire::transport` SHALL change
- **AND** no hardcoded `42420` literals SHALL exist in the consuming crates

#### Scenario: Default port is reachable on a clean install
- **WHEN** a fresh host runs the tray and the VM boots
- **THEN** the host's `connect` to `(vm-cid, 42420)` SHALL succeed within 5s of the VM's `app.started` event
- **AND** no port collision SHALL occur (vsock port space is per-CID and isolated from TCP/UDP)

### Requirement: Framing and handshake are identical to the Unix-socket transport
<!-- req-id: 010b23c5 -->
- **ID**: vsock-transport.framing.protocol-unchanged@v1
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [vsock-transport.invariant.framing-shared-with-unix, vsock-transport.invariant.wire-version-2]

The vsock transport SHALL reuse the existing
`tillandsias-control-wire` framing without modification: 4-byte big-endian
`u32` length prefix followed by a `postcard`-serialised `ControlEnvelope`.
`WIRE_VERSION`, `MAX_MESSAGE_BYTES`, and `MAX_MCP_FRAME_BYTES` SHALL retain
their current values. The `Hello`/`HelloAck` handshake uses a
`ControlEnvelope { wire_version, ... }`: the client body is
`Hello { from, capabilities }` and the server body is
`HelloAck { wire_version, server_caps }`. Mismatched versions abort the
connection. Framing and message shapes SHALL be byte-for-byte identical to the
Unix-socket variant.

@trace spec:vsock-transport

#### Scenario: Same encoder/decoder serves both transports
- **WHEN** the encoder code path is inspected
- **THEN** the same `encode` and `decode` functions SHALL serve both Unix and vsock streams
- **AND** the transport difference SHALL be isolated to `connect()` / `bind()` only

#### Scenario: Handshake version mismatch aborts cleanly
- **WHEN** a legacy client with envelope `wire_version = 1` connects to the current version-2 server
- **THEN** the server SHALL log the mismatch and close before sending `HelloAck`
- **AND** the client SHALL observe a failed/EOF handshake instead of treating the connection as ready

#### Scenario: Message size enforcement
- **WHEN** a peer sends a framed message larger than `MAX_MESSAGE_BYTES`
- **THEN** the receiver SHALL abort the connection before decoding the body
- **AND** SHALL log the abort with `spec = "vsock-transport"`

### Requirement: New `ControlMessage` variants for VM lifecycle and remote enumeration
<!-- req-id: cda66582 -->
- **ID**: vsock-transport.messages.vm-lifecycle-additions@v1
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [vsock-transport.invariant.new-variants-postcard-stable, vsock-transport.invariant.no-tokens-in-messages]

The `ControlMessage` enum SHALL be extended with the following new variants:
- `VmStatusRequest` and `VmStatusReply { phase: VmPhase, ready: bool,
  podman_ready: bool, last_event: Option<String> }` where `VmPhase` is one
  of `Provisioning | Starting | Ready | Draining | Stopped | Failed`.
- `VmShutdownRequest { drain_timeout_ms: u32 }` (no reply — the response is
  observed by the connection closing).
- `EnumerateLocalProjects` and `LocalProjectsReply { entries: Vec<ProjectEntry> }`
  where `ProjectEntry` carries `{ name, path, git_remote, mtime_unix }`.
- `CloudRefreshRequest` and `CloudRefreshReply { repos: Vec<RemoteRepo>,
  rate_limit_remaining: u32 }`.

None of the new messages SHALL carry GitHub tokens, API keys, or other
long-lived secrets — credentials remain inside the VM (see
`tillandsias-vault`).

@trace spec:vsock-transport, spec:tillandsias-vault

#### Scenario: VmStatusReply surfaces all enclave readiness states
- **WHEN** the host shell sends `VmStatusRequest` immediately after VM start
- **THEN** the reply SHALL include `phase: Starting` while podman is initialising
- **AND** the reply SHALL transition to `phase: Ready, podman_ready: true` once `podman info` succeeds inside the VM

#### Scenario: CloudRefreshReply contains no token material
- **WHEN** the host shell sends `CloudRefreshRequest`
- **THEN** the reply SHALL contain a list of repo names + URLs only
- **AND** the reply SHALL NOT contain the `gh auth token` value, OAuth refresh tokens, or any header that includes a token

#### Scenario: VmShutdownRequest is fire-and-forget
- **WHEN** the host shell sends `VmShutdownRequest { drain_timeout_ms: 10000 }`
- **THEN** the in-VM headless SHALL begin shutdown and SHALL NOT reply
- **AND** the host shell SHALL detect completion by observing the vsock connection close

### Requirement: Error model surfaces transport failures explicitly
<!-- req-id: 2bae49f5 -->
- **ID**: vsock-transport.errors.explicit-error-types@v1
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [vsock-transport.invariant.errors-enumerated, vsock-transport.invariant.errors-traced]

The transport layer SHALL define an enumerated `TransportError` with at
least these variants: `ConnectRefused`, `Disconnected`, `VersionMismatch`,
`MessageTooLarge`, `DecodeFailed`, `IoError`. Each variant SHALL carry enough
context for the host shell to build a user-facing status string, and SHALL be
emitted as a structured log event with `spec = "vsock-transport"`.

@trace spec:vsock-transport

#### Scenario: VM not yet listening surfaces as ConnectRefused
- **WHEN** the host attempts to connect before the in-VM headless has bound
- **THEN** the `connect()` call SHALL return `Err(TransportError::ConnectRefused)`
- **AND** the host shell SHALL retry per the reconnect backoff schedule

#### Scenario: Decode failure aborts the connection
- **WHEN** a malformed postcard payload arrives
- **THEN** the receiver SHALL emit `Err(TransportError::DecodeFailed)` and close the connection
- **AND** SHALL log `spec = "vsock-transport"` with the byte offset where decoding failed

### Requirement: Silent guest work remains live through capability-gated heartbeats
<!-- req-id: f2f10dae -->
- **ID**: vsock-transport.exec.heartbeat-liveness@v1
- **Modality**: MUST
- **Measurable**: true

Long-running PTY exec clients SHALL advertise `pty.heartbeat@v1`. While a
child is alive and produces no terminal bytes, the guest SHALL send an empty
`PtyData{ToHost}` frame every 30 seconds only to clients that advertised that
capability. The frame SHALL reset the shared exec idle deadline and SHALL NOT
be delivered to terminal output callbacks or mark an interactive terminal
attached. All exec readers SHALL use one default 300-second deadline,
overridable with `TILLANDSIAS_VSOCK_EXEC_IDLE_TIMEOUT_SECS`; invalid values and
values below 60 seconds SHALL fail loudly.

@trace spec:vsock-transport

#### Scenario: A silent cold image build outlives the idle deadline
- **WHEN** a guest image build emits no terminal bytes for longer than the
  configured exec idle deadline
- **AND** both peers negotiated `pty.heartbeat@v1`
- **THEN** empty heartbeat frames SHALL keep the exec connection live
- **AND** the eventual build output and `PtyClose` SHALL reach the host
- **AND** a peer that sends neither data nor heartbeat SHALL still time out

#### Scenario: Mixed-version interactive clients receive no heartbeat frames
- **WHEN** a PTY client advertises `pty.attach@v1` without
  `pty.heartbeat@v1`
- **THEN** the guest SHALL NOT emit empty heartbeat frames on that connection
- **AND** defensive host routing SHALL ignore any empty `PtyData{ToHost}` frame


### Requirement: Platform transport matrix — the host side differs, the guest side does not
<!-- req-id: d7a40e21 -->

The host↔guest transport MUST be one of the three mechanisms below, chosen by
host platform. The GUEST side is uniform on every platform: it listens on the
kernel's `AF_VSOCK` family at `CONTROL_WIRE_VSOCK_PORT`. Only the HOST side
varies.

Added 2026-08-30 from order 245 §5 P4. The audit's §4 matrix drew the boundary
one level too high — it labelled the Windows row "hvsock" as though the whole
transport were hvsock, when `transport_windows.rs` describes itself as bridging
"the host's Win32 Hyper-V network to the guest's `AF_VSOCK` listener". Naming
the boundary correctly is what makes the uniformity claim checkable.

@trace spec:vsock-transport, spec:host-guest-transport, order:245

| host | host-side mechanism | symbol | guest side |
|---|---|---|---|
| Linux | `AF_VSOCK` directly, via `tokio-vsock` | `tillandsias-control-wire` `enum Listener` variant `Vsock`, `#[cfg(all(target_os = "linux", feature = "vsock"))]` | `AF_VSOCK` |
| Linux (host-local) | Unix domain socket — same framing, no VM | `enum Listener` variant `Unix`, `#[cfg(unix)]` | n/a, headless is host-adjacent |
| Windows | Hyper-V HvSocket, addressed by a derived service GUID | `tillandsias-vm-layer` `transport_windows.rs` `fn vsock_service_guid` | `AF_VSOCK` in the WSL2 guest |
| macOS | `Virtualization.framework`'s own vsock API — **not** the `AF_VSOCK` socket family | `tillandsias-vm-layer` `transport_macos.rs` | `AF_VSOCK` in the VZ guest |

#### Scenario: The Windows service GUID is derived from the port, not configured
- **WHEN** the Windows host opens the control wire
- **THEN** the HvSocket service GUID MUST be derived from
  `CONTROL_WIRE_VSOCK_PORT` by the kernel's vsock↔HvSocket template —
  `fn vsock_service_guid` formats the port as eight lowercase hex digits
  followed by `facb-11e6-bd58-64006a7986d3`
- **AND** it MUST NOT be a separately configured identifier, because a second
  source of truth for the same endpoint can disagree with the port: the port
  requirement above and this GUID are ONE fact, and `42420` derives
  `0000a5b4-facb-11e6-bd58-64006a7986d3`
- **AND** the derivation lives in `tillandsias-vm-layer` rather than the tray so
  both the vm-layer and `tillandsias-windows-tray` `hvsocket.rs` import one
  copy — the tray re-exports it rather than re-deriving it

#### Scenario: macOS does not have AF_VSOCK and must not be assumed to
- **WHEN** host-side transport code is written or reviewed for macOS
- **THEN** it MUST use the `Virtualization.framework` connector in
  `transport_macos.rs`
- **AND** it MUST NOT assume the `AF_VSOCK` socket family is available, as it is
  on Linux and inside both guests; that module exists precisely because Apple
  does not expose vsock through the socket family

#### Scenario: The uniform guest side is what keeps the container layer identical
- **WHEN** a platform difference is proposed anywhere above the transport
- **THEN** it MUST be justified against this matrix, because the audit's
  uniformity claim rests on the differences being confined to the host side
- **AND** a difference that reaches the guest or the container layer is a
  finding, not a platform detail

**Not verified from a Linux host, and named rather than asserted:** the Windows
and macOS rows are read from source, not exercised. A Windows lane should
confirm the derived GUID resolves against a live WSL utility VM, and a macOS
lane that the `Virtualization.framework` connector is the only host-side path.

### Requirement: PTY attachment rides the control connection (`pty.attach@v1`)
<!-- req-id: 8b48a270 -->

Synced 2026-12-06 from the archived change control-wire-pty-attach (1935-dape), corrected to what shipped.

Both peers SHALL advertise `pty.attach@v1` in the handshake's capabilities: the host in `Hello` (`STANDARD_HOST_CAPABILITIES`), the guest in `HelloAck`. `ControlMessage` SHALL carry the PTY variants `PtyOpen { session_id, rows, cols, argv, env, cwd }`, `PtyData { session_id, direction: ToGuest | ToHost, bytes }`, `PtyResize { session_id, rows, cols }` and `PtyClose { session_id, exit: PtyExit { code, signal } }`, in additive postcard positions. They SHALL travel on the same control connection as every other variant.

@trace spec:vsock-transport

#### Scenario: Both peers advertise the capability
- **WHEN** the host and the guest complete the handshake
- **THEN** `Hello.capabilities` and `HelloAck` server capabilities SHALL both contain `"pty.attach@v1"`

#### Scenario: PtyOpen launches a subprocess on a fresh PTY
- **WHEN** the host sends `PtyOpen { session_id: 1, rows: 24, cols: 80, argv: ["/bin/bash"], env, cwd: None }`
- **THEN** the guest SHALL allocate a PTY pair and fork `argv` with that PTY as its controlling tty, with its environment scrubbed and set from `PtyOpen.env`
- **AND** SHALL emit the child's output as `PtyData { session_id: 1, direction: ToHost }`

#### Scenario: Input, resize and exit
- **WHEN** the host sends `PtyData { direction: ToGuest }` or `PtyResize`
- **THEN** the guest SHALL write the bytes to the PTY master, or apply `TIOCSWINSZ` so the child receives `SIGWINCH`
- **AND** when the child exits the guest SHALL emit `PtyClose` with its `code`/`signal` and stop forwarding for that session

#### Scenario: Host-initiated close terminates the subprocess
- **WHEN** the host sends `PtyClose` for a live session
- **THEN** the guest SHALL send `SIGTERM` to the child and escalate to `SIGKILL` after a 2-second grace

### Requirement: PTY session ids are host-allocated and connection-scoped
<!-- req-id: 7c43b117 -->

`session_id: u32` SHALL come from a per-connection monotonic counter on the host starting at 1 (`SessionIdAllocator`); id 0 is reserved. The guest SHALL echo the id verbatim, and keeps its sessions in a per-connection store, so a dropped connection ends every session on it.

@trace spec:vsock-transport

#### Scenario: Concurrent sessions get distinct ids
- **WHEN** the host opens two PTYs on one connection
- **THEN** their ids SHALL be 1 and 2, and the guest SHALL keep two independent PTY pairs

### Requirement: `MAX_PTY_FRAME_BYTES` bounds a single `PtyData` payload
<!-- req-id: 75a8e5c7 -->

`tillandsias-control-wire` SHALL export `MAX_PTY_FRAME_BYTES` = 64,000 bytes, at most `MAX_MESSAGE_BYTES` (a compile-time assertion). Senders SHALL chunk larger streams into several `PtyData` envelopes. The host's PTY router SHALL refuse an inbound `PtyData` larger than the cap, and the framing layer SHALL refuse any frame larger than `MAX_MESSAGE_BYTES`.

@trace spec:vsock-transport

#### Scenario: An oversized PtyData is refused
- **WHEN** a peer sends `PtyData` with `MAX_PTY_FRAME_BYTES + 1` bytes
- **THEN** the host's PTY router SHALL return an error for it instead of delivering it to the session

### Requirement: The PTY environment is pinned, not forwarded
<!-- req-id: d9a58efd -->

`PtyOpen.env` for tray-spawned PTYs SHALL be pinned constants, never copied from the tray's own environment: `TERM=xterm-256color`, `COLORTERM=truecolor` and `LANG=C.UTF-8`. `LC_ALL` SHALL NOT be set. The guest SHALL NOT pass any other host variable to the child; `PATH`, `HOME` and `USER` come from the guest's own defaults.

@trace spec:vsock-transport, spec:tillandsias-vault

#### Scenario: Token-bearing host variables never reach the child
- **WHEN** the host process has `GH_TOKEN` set
- **AND** the tray opens a PTY session
- **THEN** `PtyOpen.env` SHALL NOT contain `GH_TOKEN`, and the in-VM child SHALL NOT see it

## Invariants

### Invariant: Host CID is 2
- **ID**: vsock-transport.invariant.host-cid-is-2
- **Expression**: `host_side_connect.local_cid == VMADDR_CID_HOST == 2`
- **Measurable**: true

### Invariant: Guest CID is stable per host-process boot
- **ID**: vsock-transport.invariant.guest-cid-is-stable-per-boot
- **Expression**: `start[i].guest_cid == start[i+1].guest_cid FOR_ALL i WITHIN host_process_lifetime`
- **Measurable**: true

### Invariant: Port constant defined in control-wire
- **ID**: vsock-transport.invariant.port-constant-defined-in-control-wire
- **Expression**: `CONTROL_WIRE_VSOCK_PORT IS_DEFINED_IN tillandsias-control-wire AND == 42420`
- **Measurable**: true

### Invariant: Framing shared with Unix transport
- **ID**: vsock-transport.invariant.framing-shared-with-unix
- **Expression**: `encode AND decode ARE_SHARED_FNS BETWEEN unix AND vsock paths`
- **Measurable**: true

### Invariant: Wire version is 2 or later
- **ID**: vsock-transport.invariant.wire-version-2
- **Expression**: `WIRE_VERSION >= 2`
- **Note**: a floor, not an exact pin (order 1492-fswq). The wire is additive past v2 (it is 4 as of 2026-09-29), and an exact `== 2` left the litmus failing silently on every host once it moved. The ID keeps its name, so references stay valid.
- **Measurable**: true

### Invariant: New variants are postcard-stable
- **ID**: vsock-transport.invariant.new-variants-postcard-stable
- **Expression**: `ControlMessage variant_discriminants HAVE explicit u8 values AND NEVER reordered`
- **Measurable**: true

### Invariant: No tokens in messages
- **ID**: vsock-transport.invariant.no-tokens-in-messages
- **Expression**: `ControlMessage_fields CONTAIN no field_named_like(token|secret|key|password)`
- **Measurable**: true

### Invariant: Errors are enumerated
- **ID**: vsock-transport.invariant.errors-enumerated
- **Expression**: `TransportError IS enum AND COVERS [ConnectRefused, Disconnected, VersionMismatch, MessageTooLarge, DecodeFailed, IoError]`
- **Measurable**: true

### Invariant: Errors are traced
- **ID**: vsock-transport.invariant.errors-traced
- **Expression**: `TransportError emission EMITS log_event WITH spec="vsock-transport"`
- **Measurable**: true

### Invariant: PTY variants share the control connection
- **ID**: vsock-transport.invariant.pty-shares-control-connection
- **Expression**: `connection.port == CONTROL_WIRE_VSOCK_PORT for all PtyOpen/PtyData/PtyResize/PtyClose`
- **Measurable**: true

### Invariant: PTY frame size respects `MAX_PTY_FRAME_BYTES`
- **ID**: vsock-transport.invariant.pty-frame-size-bounded
- **Expression**: `pty_data.bytes.len() <= MAX_PTY_FRAME_BYTES for all PtyData frames on the wire`
- **Measurable**: true

### Invariant: PTY session id is connection-scoped
- **ID**: vsock-transport.invariant.pty-session-id-connection-scoped
- **Expression**: `forall session_id S: lifetime(S) is_subset_of lifetime(vsock_connection)`
- **Measurable**: true

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:vsock-handshake` — primary handshake verification.
- `litmus:vm-shutdown-drains-forges` — exercises `VmShutdownRequest` semantics.
- `litmus:vsock-exec-heartbeat` — pins capability-gated silent-work liveness, the unified timeout policy, and empty-frame suppression.
- `litmus:headless-keepalive` — the control listener stays long-lived: it accepts and handles a second and third connection after earlier ones close (order 148; red on a one-shot listener).

## Litmus Chain

Smallest actionable boundary: `cargo test -p tillandsias-control-wire
transport::vsock::tests::handshake_roundtrip --filter vsock-transport
--strict`. Runtime entry boundary: spawning the in-VM headless with
`--listen-vsock 42420` and connecting from the host with `socat
VSOCK-CONNECT:<cid>:42420 -`.

## Sources of Truth

- `cheatsheets/runtime/vsock-transport.md` — vsock CID/port mechanics and debugging.
- `cheatsheets/utils/podman-secrets.md` — discipline for keeping tokens off the wire.
- Plan: `/home/tlatoani/.claude/plans/stateless-riding-newt.md`.

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:vsock-transport" crates/ --include="*.rs"
```
