// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md
// @trace spec:tray-host-control-socket, spec:vsock-transport
//! Pure routing matrix for the two control-socket dispatchers.
//!
//! `tillandsias-headless` ships two control-wire dispatchers — one for the
//! local Unix socket (tray-side, sync, in `tray/mod.rs`) and one for
//! virtio-vsock (in-VM, async, in `vsock_server.rs`). Until now each
//! transport handled its own subset of `ControlMessage` variants and the
//! "other" arm wrote an `Error{Unsupported}` frame back. The matrices
//! were duplicated by hand and a new variant could easily land in one
//! dispatcher but not the other.
//!
//! This module is the FIRST step of the convergence packet:
//!
//!   1. A pure decision function `decide_route(msg, transport)`
//!      returns `DispatchOutcome::Handle` when the transport supports
//!      the variant, `Unsupported` when it doesn't, `ResponseOnly`
//!      for response-shaped variants that should never appear as the
//!      first frame.
//!   2. The two existing dispatchers consult this function (step 2-3
//!      of the convergence packet, a follow-on slice).
//!
//! The matrix encodes the design-question answers from
//! `plan/issues/control-socket-protocol-convergence-2026-05-25.md`:
//!
//!   * Q1: `IssueWebSession` and `EvictProject` are unix-only (OTP
//!     issuance is host-scope; the in-VM headless has no business
//!     issuing browser cookies).
//!   * Q2: `VmStatusRequest` and `VmShutdownRequest` are available
//!     on BOTH transports (Linux native has a "phase" too — useful
//!     for in-process tray ↔ headless UI consistency).
//!   * Q4: `EnumerateLocalProjects` and `CloudRefreshRequest` are on
//!     BOTH (each host's local scanner populates them).
//!   * PTY family (`PtyOpen`/`PtyData`/`PtyResize`/`PtyClose`) is
//!     vsock-only — the in-VM headless is the PTY producer.

use tillandsias_control_wire::ControlMessage;

// STAGED: items below are consumed by the convergence-packet
// items 2-3 (wiring into `tray::handle_control_connection` and
// `vsock_server::serve_connection`). Until that follow-on slice
// lands, the pure-decision surface lives here for unit testing
// without triggering `dead_code` warnings.
#[allow(dead_code)]
/// Which transport the incoming envelope arrived on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportKind {
    /// Local Unix socket (host-side, sync, served by `tray::handle_control_connection`).
    UnixSocket,
    /// Virtio-vsock (in-VM, async, served by `vsock_server::serve_connection`).
    Vsock,
}

/// Outcome of routing one `ControlMessage` variant on one transport.
///
/// Kept narrow on purpose: today both dispatchers only need to know
/// "should I run my handler" vs "should I write an Error{Unsupported}".
/// Broadcast and subscribe semantics live in the unix dispatcher's body
/// and don't need a separate enum variant yet — they're implementation
/// details, not routing decisions.
#[allow(dead_code)] // staged for convergence-packet items 2-3
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchOutcome {
    /// The transport supports this variant — run its handler.
    Handle,
    /// The transport does NOT support this variant — reply with
    /// `Error{Unsupported}` so the client doesn't hang.
    Unsupported,
    /// A response-shaped variant that should never arrive as the first
    /// frame of a connection. Treat as a protocol violation; close the
    /// connection cleanly (with an `Error{Unsupported}` if a seq is
    /// available, otherwise just drop).
    ResponseOnly,
}

/// Decide whether `transport` should handle `msg`. Pure function — no
/// I/O, no allocation, no global state. Unit-pinnable.
///
/// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md
///   (Q1/Q2/Q4 design answers)
#[allow(dead_code)] // staged for convergence-packet items 2-3
pub fn decide_route(msg: &ControlMessage, transport: TransportKind) -> DispatchOutcome {
    use ControlMessage::*;
    use DispatchOutcome::*;
    use TransportKind::*;

    match (msg, transport) {
        // Hello opens every connection on both transports.
        (Hello { .. }, _) => Handle,

        // Q1: web-session OTP issuance is unix-only.
        // The in-VM headless has no browser to issue cookies for.
        (IssueWebSession { .. } | EvictProject { .. }, UnixSocket) => Handle,
        (IssueWebSession { .. } | EvictProject { .. }, Vsock) => Unsupported,

        // 679-rp9m: the login CLI tells the host tray its token is stored.
        // Unix-only: it is a local notification to the tray on this host.
        (GithubLoginStored { .. }, UnixSocket) => Handle,
        (GithubLoginStored { .. }, Vsock) => Unsupported,
        // Order 1719-83po: the same CLI-to-tray wake for the Cloudflare login.
        (CloudflareLoginStored { .. }, UnixSocket) => Handle,
        (CloudflareLoginStored { .. }, Vsock) => Unsupported,

        // Q2: VM lifecycle queries on BOTH transports. Linux native has
        // a "phase" (Provisioning/Starting/Ready/...) too — useful for
        // UI state consistency even without a real VM.
        (VmStatusRequest { .. } | VmShutdownRequest { .. }, _) => Handle,

        // Q4: cloud refresh on BOTH transports. Each host's `gh` invocation
        // populates the response. 997-e4v2 removed EnumerateLocalProjects from
        // this arm with the rest of the local-projects surface.
        (CloudRefreshRequest { .. }, _) => Handle,

        // Order 153: Subscribe opens the server-push event stream on BOTH
        // transports — the Linux-native tray/headless local path (order 156)
        // wants the same watch-channel-driven UI updates as the vsock hop.
        (Subscribe { .. }, _) => Handle,

        // PTY family is vsock-only — the in-VM headless is the PTY
        // producer (it owns the forge container's session). The unix
        // dispatcher would have nothing useful to do here.
        // PtyStdinEof (925-eofi) and PtyOpenData (926-bin4) join the family. It is listed with the
        // others rather than in its own row because it IS the same family: a
        // host->guest signal about an open PTY session. Being absent from this
        // matrix is not a silent no-op — the vsock loop answers Unsupported and
        // the caller sees `variant PtyStdinEof not supported on the in-VM vsock
        // transport`, which is how this omission was caught on the first live
        // run rather than by reading the code — TWICE now. The 926-bin4 entry
        // was missed the same way and caught the same way, on the first live
        // probe, by this matrix refusing a variant it did not know. That is the
        // property to preserve here: an unregistered variant must never become a
        // quiet pass-through.
        (
            PtyOpen { .. }
            | PtyData { .. }
            | PtyResize { .. }
            | PtyClose { .. }
            | PtyStdinEof { .. }
            | PtyOpenData { .. },
            Vsock,
        ) => Handle,
        (
            PtyOpen { .. }
            | PtyData { .. }
            | PtyResize { .. }
            | PtyClose { .. }
            | PtyStdinEof { .. }
            | PtyOpenData { .. },
            UnixSocket,
        ) => Unsupported,

        // SetVsockForwardTarget is vsock-only and host->guest: the TRAY learns
        // the host endpoint from its own environment and tells the guest, which
        // is a fact only the host side can know (order 1309-rb3p). Registered
        // here deliberately rather than left to a catch-all — the comment above
        // records that an unregistered variant answering Unsupported is how two
        // earlier omissions were caught on their first live run, and that
        // property is worth more than the line it costs.
        (SetVsockForwardTarget { .. }, Vsock) => Handle,
        (SetVsockForwardTarget { .. }, UnixSocket) => Unsupported,
        // 2456-lrly: the tray asks for the live Lemonade lanes, vsock only.
        (LemonadeLanesRequest { .. }, Vsock) => Handle,
        (LemonadeLanesRequest { .. }, UnixSocket) => Unsupported,
        // 2764-kezp: the tray says why its host's Lemonade is not relayed.
        (LemonadeHostState { .. }, Vsock) => Handle,
        (LemonadeHostState { .. }, UnixSocket) => Unsupported,

        // HostClockSync (1503-qrgz) is vsock-only and host->guest: only the
        // host knows its wall clock survived a sleep the VM did not run through.
        // A unix-socket peer is already on the host's clock.
        (HostClockSync { .. }, Vsock) => Handle,
        (HostClockSync { .. }, UnixSocket) => Unsupported,

        // DeliverCredentials and GetVaultHandover are vsock-only (for in-VM credential delivery/handover)
        (DeliverCredentials { .. } | GetVaultHandover { .. }, Vsock) => Handle,
        (DeliverCredentials { .. } | GetVaultHandover { .. }, UnixSocket) => Unsupported,

        // GithubLoginStatusRequest is vsock-only.
        (GithubLoginStatusRequest { .. }, Vsock) => Handle,
        (GithubLoginStatusRequest { .. }, UnixSocket) => Unsupported,

        // Order 1719-83po: whether a Cloudflare login is stored is a GUEST
        // Vault fact, asked by the macOS/Windows trays over vsock. A Linux
        // tray reads its own Vault, so the unix socket has no handler.
        (CloudflareLoginStatusRequest { .. }, Vsock) => Handle,
        (CloudflareLoginStatusRequest { .. }, UnixSocket) => Unsupported,

        // Order 333: MetricsSnapshotRequest is vsock-only. The samples are
        // GUEST facts — per-container cgroup counters and per-mount I/O for
        // the enclave's own containers — so only the in-VM headless can
        // answer them. That is the whole point of the packet: macOS and
        // Windows trays read guest metrics over the control wire instead of
        // needing a TCP path into the VM.
        (MetricsSnapshotRequest { .. }, Vsock) => Handle,
        (MetricsSnapshotRequest { .. }, UnixSocket) => Unsupported,

        // McpFrame is the host-browser-mcp tunnel between forge and tray
        // — it flows ONLY across the local Unix socket (the forge in-VM
        // has no direct host-browser dependency). Vsock side rejects.
        (McpFrame { .. }, UnixSocket) => Handle,
        (McpFrame { .. }, Vsock) => Unsupported,

        // Response-shaped variants: HelloAck, IssueAck, Error, every *Reply.
        // These NEVER appear as the first frame of a connection — they're
        // the SERVER's writes to a client's request seq. Arriving as an
        // inbound first frame means a peer is confused; reject.
        (
            HelloAck { .. }
            | IssueAck { .. }
            | Error { .. }
            | VmStatusReply { .. }
            | CloudRefreshReply { .. }
            | DeliverCredentialsReply { .. }
            | VaultHandoverReply { .. }
            | GithubLoginStatusReply { .. }
            | CloudflareLoginStatusReply { .. }
            | SubscribeAck
            | VmStatusPush { .. }
            | LoginStatePush { .. }
            | CloudProjectsPush { .. }
            | FlowStatePush { .. }
            | ProgressPush { .. }
            | MetricsSnapshotReply { .. }
            | LemonadeLanesReply { .. },
            _,
        ) => ResponseOnly,

        // `#[non_exhaustive]` on the enum: a future variant we haven't
        // taught the matrix about. Default to Unsupported so the
        // operator sees an explicit Error{Unsupported} rather than
        // silent drop. The unit test below catches this for every
        // currently-declared variant; the wildcard is forward-defence
        // only.
        _ => Unsupported,
    }
}

#[cfg(test)]
mod tests {

    use super::*;
    use tillandsias_control_wire::{ControlMessage, ErrorCode, PtyDirection, PtyExit, VmPhase};

    /// ORDER 1309-rb3p. The host→guest target must be HANDLED on vsock and
    /// REFUSED on the unix socket — and refused by NAME, not by falling into a
    /// catch-all. This matrix's own comment records that an unregistered
    /// variant answering Unsupported is how two earlier omissions were caught
    /// on their first live run; this asserts the registration exists so that
    /// property is not quietly spent.
    /// ORDER 2456-lrly: the lane request is registered by name, vsock only,
    /// and its reply never opens a connection.
    #[test]
    fn lemonade_lanes_request_is_vsock_only() {
        let req = ControlMessage::LemonadeLanesRequest { seq: 1 };
        assert_eq!(
            decide_route(&req, TransportKind::Vsock),
            DispatchOutcome::Handle
        );
        assert_eq!(
            decide_route(&req, TransportKind::UnixSocket),
            DispatchOutcome::Unsupported
        );
        let reply = ControlMessage::LemonadeLanesReply {
            seq: 1,
            boot_id: String::new(),
            lanes: vec![],
        };
        assert_eq!(
            decide_route(&reply, TransportKind::Vsock),
            DispatchOutcome::ResponseOnly
        );
    }

    #[test]
    fn set_vsock_forward_target_is_vsock_only() {
        use ControlMessage::SetVsockForwardTarget as T;
        assert_eq!(
            decide_route(
                &T {
                    cid: 2,
                    port: 42421
                },
                TransportKind::Vsock
            ),
            DispatchOutcome::Handle,
            "the tray tells the guest the host endpoint over vsock"
        );
        assert_eq!(
            decide_route(
                &T {
                    cid: 2,
                    port: 42421
                },
                TransportKind::UnixSocket
            ),
            DispatchOutcome::Unsupported,
            "nothing on the unix path can know the host's vsock port"
        );
    }

    /// ORDER 1503-qrgz. The host's clock reading is HANDLED on vsock and
    /// refused BY NAME on the unix socket (a unix peer already shares the
    /// host's clock).
    #[test]
    fn host_clock_sync_is_vsock_only() {
        let msg = ControlMessage::HostClockSync {
            seq: 1,
            host_unix_ms: 1_790_706_540_000,
        };
        assert_eq!(
            decide_route(&msg, TransportKind::Vsock),
            DispatchOutcome::Handle
        );
        assert_eq!(
            decide_route(&msg, TransportKind::UnixSocket),
            DispatchOutcome::Unsupported
        );
    }

    /// Construct one envelope per variant for the matrix tests. Keeps
    /// the test bodies short.
    fn one_of_each() -> Vec<(ControlMessage, &'static str)> {
        vec![
            (
                ControlMessage::Hello {
                    from: "x".into(),
                    capabilities: vec![],
                    build_version: None,
                },
                "Hello",
            ),
            (
                ControlMessage::HelloAck {
                    wire_version: 2,
                    server_caps: vec![],
                    build_version: None,
                },
                "HelloAck",
            ),
            (
                ControlMessage::IssueWebSession {
                    project_label: "p".into(),
                    cookie_value: [0u8; 32],
                },
                "IssueWebSession",
            ),
            (ControlMessage::IssueAck { seq_acked: 1 }, "IssueAck"),
            (
                ControlMessage::Error {
                    seq_in_reply_to: None,
                    code: ErrorCode::Unsupported,
                    message: "x".into(),
                },
                "Error",
            ),
            (
                ControlMessage::EvictProject {
                    project_label: "p".into(),
                },
                "EvictProject",
            ),
            (
                ControlMessage::McpFrame {
                    session_id: 1,
                    payload: vec![],
                },
                "McpFrame",
            ),
            (
                ControlMessage::VmStatusRequest { seq: 1 },
                "VmStatusRequest",
            ),
            (
                ControlMessage::VmStatusReply {
                    seq_in_reply_to: 1,
                    phase: VmPhase::Ready,
                    podman_ready: true,
                    last_event: None,
                },
                "VmStatusReply",
            ),
            (
                ControlMessage::VmShutdownRequest {
                    seq: 1,
                    drain_timeout_ms: 0,
                },
                "VmShutdownRequest",
            ),
            (
                ControlMessage::CloudRefreshRequest { seq: 1 },
                "CloudRefreshRequest",
            ),
            (
                ControlMessage::CloudRefreshReply {
                    seq_in_reply_to: 1,
                    projects: vec![],
                    outcome: tillandsias_control_wire::CloudRefreshOutcome::Ok,
                },
                "CloudRefreshReply",
            ),
            (
                ControlMessage::PtyOpen {
                    session_id: 1,
                    rows: 24,
                    cols: 80,
                    argv: vec!["/bin/sh".into()],
                    env: vec![],
                    cwd: None,
                },
                "PtyOpen",
            ),
            (
                ControlMessage::PtyData {
                    session_id: 1,
                    direction: PtyDirection::ToGuest,
                    bytes: vec![],
                },
                "PtyData",
            ),
            (
                ControlMessage::PtyResize {
                    session_id: 1,
                    cols: 80,
                    rows: 24,
                },
                "PtyResize",
            ),
            (
                ControlMessage::PtyClose {
                    session_id: 1,
                    exit: PtyExit {
                        code: 0,
                        signal: None,
                    },
                },
                "PtyClose",
            ),
            (
                ControlMessage::DeliverCredentials {
                    seq: 1,
                    unseal_share_b64: None,
                    installation_uuid: "uuid".to_string(),
                    root_token: None,
                },
                "DeliverCredentials",
            ),
            (
                ControlMessage::DeliverCredentialsReply {
                    seq_in_reply_to: 1,
                    success: true,
                    outcome: tillandsias_control_wire::DeliverCredentialsOutcome::Accepted,
                },
                "DeliverCredentialsReply",
            ),
            (
                ControlMessage::GetVaultHandover { seq: 1 },
                "GetVaultHandover",
            ),
            (
                ControlMessage::VaultHandoverReply {
                    seq_in_reply_to: 1,
                    unseal_share_b64: None,
                    root_token: None,
                },
                "VaultHandoverReply",
            ),
            (
                ControlMessage::GithubLoginStatusRequest { seq: 1 },
                "GithubLoginStatusRequest",
            ),
            (
                ControlMessage::CloudflareLoginStatusRequest { seq: 1 },
                "CloudflareLoginStatusRequest",
            ),
            (
                ControlMessage::CloudflareLoginStatusReply {
                    seq_in_reply_to: 1,
                    logged_in: Some(false),
                },
                "CloudflareLoginStatusReply",
            ),
            (
                ControlMessage::GithubLoginStatusReply {
                    seq_in_reply_to: 1,
                    logged_in: true,
                    handle: Some("test-user".to_string()),
                },
                "GithubLoginStatusReply",
            ),
            (
                ControlMessage::Subscribe {
                    topics: vec![tillandsias_control_wire::SubscriptionTopic::VmStatus],
                },
                "Subscribe",
            ),
            (ControlMessage::SubscribeAck, "SubscribeAck"),
            (
                ControlMessage::VmStatusPush {
                    seq: 1,
                    phase: VmPhase::Ready,
                    podman_ready: true,
                    last_event: None,
                },
                "VmStatusPush",
            ),
            (
                ControlMessage::LoginStatePush {
                    seq: 1,
                    logged_in: true,
                    handle: Some("test-user".to_string()),
                },
                "LoginStatePush",
            ),
            (
                ControlMessage::CloudProjectsPush {
                    seq: 1,
                    projects: vec![],
                },
                "CloudProjectsPush",
            ),
            (
                ControlMessage::MetricsSnapshotRequest { seq: 1 },
                "MetricsSnapshotRequest",
            ),
            (
                ControlMessage::MetricsSnapshotReply {
                    seq_in_reply_to: 1,
                    snapshot: tillandsias_control_wire::MetricsSnapshotWire {
                        sampled_at_unix: 0,
                        containers: vec![],
                        mounts: vec![],
                    },
                },
                "MetricsSnapshotReply",
            ),
            (
                ControlMessage::FlowStatePush {
                    seq: 1,
                    source: tillandsias_control_wire::FlowSource::Login {
                        provider: "github".into(),
                    },
                    from_state: "auth.github.token-collected".into(),
                    to_state: "auth.github.blocked".into(),
                    reason: Some("persist(ca_bundle)".into()),
                    ts_unix: 1721779200,
                },
                "FlowStatePush",
            ),
            (
                ControlMessage::ProgressPush {
                    seq: 1,
                    event: tillandsias_control_wire::ProgressEvent {
                        task: "provision".into(),
                        parent: None,
                        label: "Provisioning".into(),
                        kind: tillandsias_control_wire::ProgressKind::Done,
                        ts_unix_ms: 0,
                    },
                },
                "ProgressPush",
            ),
        ]
    }

    /// Exhaustively pin the unix-socket matrix against the
    /// `control-socket-protocol-convergence-2026-05-25` Q1/Q2/Q4 answers.
    #[test]
    fn unix_socket_routing_matrix() {
        for (msg, name) in one_of_each() {
            let expected = match name {
"Hello"
| "IssueWebSession"
| "EvictProject"
| "McpFrame"
| "VmStatusRequest"
| "VmShutdownRequest"
| "CloudRefreshRequest"
| "Subscribe" => DispatchOutcome::Handle,
"PtyOpen"
| "PtyData"
| "PtyResize"
| "PtyClose"
| "DeliverCredentials"
| "GetVaultHandover"
| "GithubLoginStatusRequest"
| "CloudflareLoginStatusRequest"
// Order 333: guest-only facts (cgroup + /proc sampling).
| "MetricsSnapshotRequest" => DispatchOutcome::Unsupported,
"HelloAck"
| "IssueAck"
| "Error"
| "VmStatusReply"
| "CloudRefreshReply"
| "DeliverCredentialsReply"
| "VaultHandoverReply"
| "GithubLoginStatusReply"
| "CloudflareLoginStatusReply"
| "SubscribeAck"
| "VmStatusPush"
| "LoginStatePush"
| "CloudProjectsPush"
| "FlowStatePush"
| "ProgressPush"
| "MetricsSnapshotReply" => DispatchOutcome::ResponseOnly,
_ => unreachable!("test fixture missing case for {name}"),
            };
            assert_eq!(
                decide_route(&msg, TransportKind::UnixSocket),
                expected,
                "unix-socket routing mismatch for {name}"
            );
        }
    }

    /// Exhaustively pin the vsock matrix. Diverges from unix on:
    ///   * IssueWebSession / EvictProject → Unsupported (Q1)
    ///   * McpFrame       → Unsupported (host-only tunnel)
    ///   * PTY family     → Handle (vsock is the PTY producer)
    #[test]
    fn vsock_routing_matrix() {
        for (msg, name) in one_of_each() {
            let expected = match name {
                "Hello"
                | "VmStatusRequest"
                | "VmShutdownRequest"
                | "CloudRefreshRequest"
                | "PtyOpen"
                | "PtyData"
                | "PtyResize"
                | "PtyClose"
                | "DeliverCredentials"
                | "GetVaultHandover"
                | "GithubLoginStatusRequest"
                | "CloudflareLoginStatusRequest"
                | "MetricsSnapshotRequest"
                | "Subscribe" => DispatchOutcome::Handle,
                "IssueWebSession" | "EvictProject" | "McpFrame" => DispatchOutcome::Unsupported,
                "HelloAck"
                | "IssueAck"
                | "Error"
                | "VmStatusReply"
                | "CloudRefreshReply"
                | "DeliverCredentialsReply"
                | "VaultHandoverReply"
                | "GithubLoginStatusReply"
                | "CloudflareLoginStatusReply"
                | "SubscribeAck"
                | "VmStatusPush"
                | "LoginStatePush"
                | "CloudProjectsPush"
                | "FlowStatePush"
                | "ProgressPush"
                | "MetricsSnapshotReply" => DispatchOutcome::ResponseOnly,
                _ => unreachable!("test fixture missing case for {name}"),
            };
            assert_eq!(
                decide_route(&msg, TransportKind::Vsock),
                expected,
                "vsock routing mismatch for {name}"
            );
        }
    }

    /// Symmetric variants pinned at once: every variant that the
    /// convergence packet says is "both transports" must agree.
    #[test]
    fn symmetric_variants_match_on_both_transports() {
        let symmetric = [
            ControlMessage::Hello {
                from: "x".into(),
                capabilities: vec![],
                build_version: None,
            },
            ControlMessage::VmStatusRequest { seq: 1 },
            ControlMessage::VmShutdownRequest {
                seq: 1,
                drain_timeout_ms: 0,
            },
            ControlMessage::CloudRefreshRequest { seq: 1 },
            ControlMessage::Subscribe {
                topics: vec![tillandsias_control_wire::SubscriptionTopic::VmStatus],
            },
        ];
        for msg in &symmetric {
            assert_eq!(
                decide_route(msg, TransportKind::UnixSocket),
                decide_route(msg, TransportKind::Vsock),
                "symmetric variant routed differently: {msg:?}"
            );
        }
    }

    /// A `ResponseOnly` arrival is a protocol violation regardless of
    /// transport. Pin it.
    #[test]
    fn response_shaped_variants_are_response_only_on_both_transports() {
        let resp = [
            ControlMessage::HelloAck {
                wire_version: 2,
                server_caps: vec![],
                build_version: None,
            },
            ControlMessage::IssueAck { seq_acked: 1 },
            ControlMessage::Error {
                seq_in_reply_to: None,
                code: ErrorCode::Unsupported,
                message: "x".into(),
            },
            ControlMessage::VmStatusReply {
                seq_in_reply_to: 1,
                phase: VmPhase::Ready,
                podman_ready: true,
                last_event: None,
            },
            ControlMessage::CloudRefreshReply {
                seq_in_reply_to: 1,
                projects: vec![],
                outcome: tillandsias_control_wire::CloudRefreshOutcome::Ok,
            },
            ControlMessage::DeliverCredentialsReply {
                seq_in_reply_to: 1,
                success: true,
                outcome: tillandsias_control_wire::DeliverCredentialsOutcome::Accepted,
            },
            ControlMessage::VaultHandoverReply {
                seq_in_reply_to: 1,
                unseal_share_b64: None,
                root_token: None,
            },
            ControlMessage::GithubLoginStatusReply {
                seq_in_reply_to: 1,
                logged_in: true,
                handle: Some("user".to_string()),
            },
            ControlMessage::CloudflareLoginStatusReply {
                seq_in_reply_to: 1,
                logged_in: None,
            },
            ControlMessage::SubscribeAck,
            ControlMessage::VmStatusPush {
                seq: 1,
                phase: VmPhase::Ready,
                podman_ready: true,
                last_event: None,
            },
            ControlMessage::LoginStatePush {
                seq: 1,
                logged_in: true,
                handle: Some("user".to_string()),
            },
            ControlMessage::CloudProjectsPush {
                seq: 1,
                projects: vec![],
            },
            ControlMessage::FlowStatePush {
                seq: 1,
                source: tillandsias_control_wire::FlowSource::Login {
                    provider: "github".into(),
                },
                from_state: "auth.github.token-collected".into(),
                to_state: "auth.github.blocked".into(),
                reason: Some("persist(ca_bundle)".into()),
                ts_unix: 1721779200,
            },
            ControlMessage::ProgressPush {
                seq: 1,
                event: tillandsias_control_wire::ProgressEvent {
                    task: "provision".into(),
                    parent: None,
                    label: "Provisioning".into(),
                    kind: tillandsias_control_wire::ProgressKind::Done,
                    ts_unix_ms: 0,
                },
            },
        ];
        for msg in &resp {
            assert_eq!(
                decide_route(msg, TransportKind::UnixSocket),
                DispatchOutcome::ResponseOnly
            );
            assert_eq!(
                decide_route(msg, TransportKind::Vsock),
                DispatchOutcome::ResponseOnly
            );
        }
    }
}
