# ARCHIVED 2026-12-06 (order 1935-dape, tlatoanis-macbook-air). Shipped: the four Pty* variants, the in-VM handler, the host-side PtySession/pump/allocator and both tray backends. Synced, CORRECTED to what shipped, into openspec/specs/vsock-transport. NOT synced: peer-capability gating (carried to 2640-6fpb) and the 250 ms control-plane fairness guarantee (carried to 2640-9vnj).

## 1. Control wire enum + constants

- [x] 1.1 Add `PtyDirection { ToGuest, ToHost }` and `PtyExit { code: i32, signal: Option<i32> }` types to `crates/tillandsias-control-wire/src/lib.rs`.
- [x] 1.2 Add four `ControlMessage` variants: `PtyOpen`, `PtyData`, `PtyResize`, `PtyClose` per `proposal.md`.
- [x] 1.3 Add `pub const MAX_PTY_FRAME_BYTES: usize = 65_536` next to `MAX_MESSAGE_BYTES`. (Invariant enforced by `max_pty_frame_fits_under_max_message` test rather than module-scope `debug_assert!`, which Rust doesn't support at that position.)
- [x] 1.4 Update postcard roundtrip tests in `lib.rs#tests` to cover each new variant (PtyOpen full, PtyData empty + full chunk, PtyResize, PtyClose normal + signal). Done in commit landing alongside this checkmark.
- [x] 1.5 Add a `Hello.capabilities` constant `pub const CAP_PTY_ATTACH_V1: &str = "pty.attach@v1";` and reference it in tests.

## 2. Capability gating + session id allocator

- [x] 2.1 Add `PtySessionAllocator` (per-connection AtomicU32 starting at 1) in `crates/tillandsias-control-wire/src/transport.rs`. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): shipped as `SessionIdAllocator` (AtomicU32, first id 1) in crates/tillandsias-host-shell/src/pty/mod.rs, not in control-wire; test session_ids_are_monotonic_from_one
- [-] 2.2 Extend the connection handshake to capture peer capabilities from `HelloAck`. Expose `Connection::peer_supports(cap: &str) -> bool`. — NOT done as written: the host client exposes `server_caps()` (vsock_client.rs) and gates Cloudflare variants on it, but no Pty* send checks `pty.attach@v1`. Carried to 2640-6fpb
- [-] 2.3 Add a debug_assertion in the connection's `send(envelope)` that any `Pty*` body requires `peer_supports(CAP_PTY_ATTACH_V1)`; treat violation as a programming error. — not done; carried to 2640-6fpb with 2.2
- [x] 2.4 Add `TransportError::MessageTooLarge` validation on receive for `PtyData.bytes.len() > MAX_PTY_FRAME_BYTES` — close connection with the documented diagnostic. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air), in a different shape: PtyRouter::route refuses a PtyData over MAX_PTY_FRAME_BYTES (test oversized_inbound_frame_rejected), and the framing layer refuses any frame over MAX_MESSAGE_BYTES ("control frame too large"); there is no MessageTooLarge variant. The synced spec says what shipped

## 3. Host-side `tillandsias-host-shell::pty`

- [x] 3.1 Create `crates/tillandsias-host-shell/src/pty/mod.rs` exposing `PtySession::open(conn: &Connection, opts: PtyOpenOpts) -> Result<PtySession>`. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): crates/tillandsias-host-shell/src/pty/mod.rs (PtySession::open)
- [x] 3.2 Unix path: implement `PtySession::new_unix` using `nix::pty::openpty` + `tokio::process::Command` to fork a host-side helper that owns the slave fd. Master fd is owned by `PtySession`. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): pty/unix.rs (openpty(3) master), driven by the macOS tray attach_client.rs
- [x] 3.3 Windows path: stub `PtySession::new_windows` with a `#[cfg(windows)]` ConPTY implementation (`CreatePseudoConsole`); detailed work owned by the Windows tray change. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): pty/windows.rs ConPtyMaster (CreatePseudoConsole / ResizePseudoConsole)
- [x] 3.4 Implement `PtySession::pump_io()` — spawns two tokio tasks: (a) reads master fd, encodes `PtyData{ToGuest}` envelopes capped at `MAX_PTY_FRAME_BYTES`, sends via connection; (b) consumes `PtyData{ToHost}` envelopes from the connection's session-id-routed receiver and writes to the master fd. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): pump_io<M: PtyMaster> (test pump_bridges_both_directions_and_closes)
- [x] 3.5 Implement `PtySession::resize(rows, cols)` — sends `PtyResize` on the connection and updates local TIOCSWINSZ via `nix::sys::termios`/`ioctl` as appropriate. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): PtySession::resize + PtyResizeSender
- [x] 3.6 Implement `PtySession::close()` — sends host-initiated `PtyClose`, then `drop`s the master fd. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): PtySession::close
- [x] 3.7 Add per-session bounded channel (capacity 256 frames) per design D3. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): SESSION_CHANNEL_CAPACITY = 256
- [x] 3.8 Unit tests with `FakeConnection`: open, write, resize, close roundtrip; concurrent two-session interleaving; oversized frame rejection. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): open_write_resize_close_roundtrip, two_sessions_interleave_by_id, oversized_inbound_frame_rejected (cargo test -p tillandsias-host-shell: 107 passed)

## 4. In-VM `tillandsias-headless` handler

- [x] 4.1 Add `crates/tillandsias-headless/src/pty_handler.rs` registered as a `ControlMessage` dispatch.
- [x] 4.2 On `PtyOpen`: allocate PTY pair via `nix::pty::openpty`, fork+exec `argv` with slave as controlling tty, env scrubbed and re-set per `PtyOpen.env` (no host-env inheritance), `cwd` set if Some.
- [x] 4.3 Spawn a tokio task reading the master fd; emit `PtyData{ToHost}` frames chunked at `MAX_PTY_FRAME_BYTES`. **Follow-up note:** master fd wraps in `tokio::fs::File` (blocking-pool); switch to `tokio::io::unix::AsyncFd<OwnedFd>` to make the e2e roundtrip test pass deterministically. Two pump tests are `#[ignore]` pending the AsyncFd rewrite; the build + dispatch wiring are validated by the non-ignored tests.
- [x] 4.4 On incoming `PtyData{ToGuest}`: write to master fd.
- [x] 4.5 On `PtyResize`: invoke `TIOCSWINSZ` ioctl on master fd.
- [x] 4.6 On host-initiated `PtyClose`: SIGTERM the child PID; escalate to SIGKILL after 2-second grace.
- [x] 4.7 On child exit (`waitpid`): emit `PtyClose` with `code`/`signal` populated; release session resources.
- [-] 4.8 Gate the entire handler behind a `--enable-pty-attach` CLI flag during rollout; default off in v1, on by v2. (DEFERRED — handler currently always-on when `listen-vsock` feature is built; CLI flag adds value once the AsyncFd rewrite makes e2e green.) — DROPPED 2026-12-06 (1935-dape): the AsyncFd rewrite landed (pty_handler.rs), the handler ships on and advertises pty.attach@v1, and every tray forge lane depends on it; a default-off flag would now disable the product

## 5. Wire-level integration tests

- [-] 5.1 Create `crates/tillandsias-control-wire/tests/pty_attach_integration.rs`: spawn an in-process `Connection` pair, run `/bin/echo hello` via PtyOpen, assert PtyData chunks contain `hello\n`, assert PtyClose with `code: 0`. — not done; carried to 2640-9vnj
- [-] 5.2 Add test for backpressure scenario per design D3: saturate a session with a 10 MB stream; concurrently inject a `VmStatusRequest`; assert reply latency < 250 ms. — not done; the fairness requirement is unverified, so it is NOT synced; carried to 2640-9vnj
- [-] 5.3 Add test for capability gating: simulate a peer without `pty.attach@v1` in `HelloAck`; assert `PtySession::open` returns `PeerLacksCapability` error. — not done; carried to 2640-6fpb (no PeerLacksCapability error exists)

## 6. Developer CLI for smoke testing

- [-] 6.1 Add `cargo run -p tillandsias-host-shell --bin pty-test -- --vsock-cid <CID> --port 42420 -- /bin/bash` to verify the wire end-to-end without the tray binary. — superseded: the wire is driven end to end by the trays (macOS attach_client.rs, Windows ConPTY bridge) and the tray CLI lanes (--opencode, --exec-guest); no separate pty-test binary was built
- [-] 6.2 Document usage in `crates/tillandsias-host-shell/README.md`. — superseded: the wire is driven end to end by the trays (macOS attach_client.rs, Windows ConPTY bridge) and the tray CLI lanes (--opencode, --exec-guest); no separate pty-test binary was built

## 7. Spec sync

- [x] 7.1 Run `/opsx:sync control-wire-pty-attach` to merge the delta into `openspec/specs/vsock-transport/spec.md`. — done 2026-12-06 (1935-dape) by hand, CORRECTED to what shipped (64,000-byte frames, router-level oversize refusal, pinned TERM/COLORTERM/LANG). The capability-gating and fairness requirements were NOT synced; they stay in this archived delta, carried to 2640-6fpb and 2640-9vnj
- [-] 7.2 Regenerate `openspec/specs/vsock-transport/TRACES.md`. — not applicable: openspec/specs/vsock-transport has no TRACES.md
- [-] 7.3 Add cross-reference notes in `openspec/specs/macos-native-tray/spec.md` and `openspec/specs/windows-native-tray/spec.md` pointing at `pty.attach@v1`. — macos-native-tray already names pty.attach@v1; windows-native-tray gets its note with 2640-6fpb

## 8. Verify

- [x] 8.1 Run `openspec validate control-wire-pty-attach` — expect "valid". — see the PR for `openspec validate` on the synced spec
- [x] 8.2 Run `cargo test -p tillandsias-control-wire` — all green. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): 91 passed, 0 failed
- [x] 8.3 Run `cargo test -p tillandsias-host-shell` — all green. — verified 2026-12-06 (1935-dape, tlatoanis-macbook-air): 107 passed, 0 failed
- [-] 8.4 Run `cargo test -p tillandsias-headless --features pty-attach` — all green. — no `pty-attach` feature exists (the handler builds with listen-vsock on Unix targets); Linux-only crate, run by the land gate, not on this host
- [-] 8.5 Smoke test on a real Fedora 44 Core VM: launch `pty-test`, run `bash -c 'for i in $(seq 1 5); do echo "line $i"; done; exit 7'`, observe lines streamed back, observe `PtyClose { code: 7 }`. — superseded by the release smokes: every tray --opencode lane is a PTY attach through this wire (macOS in-place smoke, v56.12.6.1)

## 9. Archive

- [x] 9.1 Once verified, run `/opsx:archive control-wire-pty-attach`. — archived 2026-12-06 (1935-dape)
