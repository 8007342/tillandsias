# Refreshed 2026-12-06 (2645-iasr, yoga): ticks cite land commits on linux-next; every open group names its row state. Not archived: 15 live rows build against these deltas.

## 1. Linux: approval broker and record (order 1879-5jkt)

- [x] 1.1 Write the statement canonicaliser and a fixture that fails today (no `tillandsias approval` subcommand)
- [x] 1.2 Broker module in tillandsias-headless: nonce issue, expiry, single use, journal
- [x] 1.3 `tillandsias approval request|verify` CLI; SSHSIG via `ssh-keygen -Y sign/verify`, namespace `tillandsias-approval@v1`
- [x] 1.4 Note writer for `refs/notes/tillandsias/approvals` (append-only per commit) and the `Approved-by:` trailer text; host tools that make merge commits carry it once 4.3 wraps them

## 2. Linux: key enrolment (order 1880-9wpd) — open, row(s) `ready` as of 2026-12-06

- [ ] 2.1 Enrol an `ed25519-sk -O verify-required` key from the tray; write allowed-signers into mirror state
- [ ] 2.2 polkit action `org.tillandsias.approve` with `auth_self` for the software fallback; key sealed in Vault
- [ ] 2.3 Statement `strength` reflects the path actually used

## 3. Linux: mirror verification (order 1881-ynjn) — open, row(s) `ready` as of 2026-12-06

- [ ] 3.1 pre-receive: verify approval notes for integration/default updates from the seed; refuse before relay
- [ ] 3.2 Fixture: unapproved, expired, mismatched and valid pushes; work refs ungated
- [ ] 3.3 Seed the Tillandsias project `warn`, then `enforced` after enrolment

## 4. Linux: gate table in host tools and scripts (order 1882-kkww) — open, row(s) `ready` as of 2026-12-06

- [ ] 4.1 Gate table; `cost` marker on descriptors; `handle_mcp_jsonrpc` returns `awaiting_approval`
- [ ] 4.2 Ignore agent-supplied approval arguments
- [ ] 4.3 Wrap `gh workflow run` and integration-branch PR creation in host scripts and skills
- [ ] 4.4 Coordinate with order 1853-qr4h so its deploy tool is born gated — 1853-qr4h is `implemented`

## 5. Linux: dialog (order 1883-c8xr)

- [x] 5.1 Curated sentence table and lint test — landed 14f5fe1bf (approval_sentences.rs, calm-lint tests); row stays `ready` for 5.2-5.3
- [ ] 5.2 Mācron SVG poses per action kind, workshop scene with existing tillandsia SVGs; check against the macron.dev canon QA list
- [ ] 5.3 GTK4 `tillandsias-approval-dialog`, argv-only launch, normal window level

## 6. Linux: lifecycle splash (order 1884-ptnt) — open, row(s) `ready` as of 2026-12-06

- [ ] 6.1 Stage-to-scene map from `TrayStatusStage`; stall timer per stage
- [ ] 6.2 Splash window, normal level, closable; shutdown reversal

## 7. Linux: first-use download window (order 1885-2r2f) — open, row(s) `ready` as of 2026-12-06

- [ ] 7.1 Read the PR #650 download manifest; needed vs removable
- [ ] 7.2 `statvfs` storage bar; window; download starts only on Approve

## 8. macOS and Windows (orders 1886-hf9j, 1887-n244, 1888-e3yh, 1889-dr6k) — open, row(s) `ready` as of 2026-12-06

- [ ] 8.1 macOS: Secure Enclave key (CryptoKit, wrapped blob), LAContext, SSHSIG ecdsa-sha2-nistp256 envelope, AppKit dialog — partly landed 10183b92b (Secure Enclave key and SSHSIG envelope in approval_signer.rs); LAContext and the AppKit dialog are still open
- [ ] 8.2 macOS: splash and download window (URL volume resource values)
- [ ] 8.3 Windows: measure Hello signature padding; KeyCredentialManager signer or WebAuthn fallback; SSHSIG envelope; dialog
- [ ] 8.4 Windows: splash and download window (GetDiskFreeSpaceExW)

## 9. Operator rulings 2026-10-25 (second round)

- [ ] 9.1 Grants in Vault, signed, four scopes plus standing; Vault policy and audit device [1890-yc53]
- [ ] 9.2 SELinux policy module confining the broker and grant credential [1890-dv7j]
- [ ] 9.3 Budget policy and counters for daily, extra and stable-promotion runs [1890-wvs7]
- [ ] 9.4 Per-host rollout mode (present, allow, enforced), visible in the tray and in --diagnose; macuahuitl in allow [1890-ri3y]
- [ ] 9.5 Branch-discipline `promotions:` with approval-required entries in the seed and the hook [1890-jk4j]
- [ ] 9.6 Generated Mācron art through image.generate (1874-kkrc), approved by the operator before shipping [1890-hjk5] — 1890-hjk5 `blocked`
- [ ] 9.7 macron.dev lessons-learned post (low priority) [1890-zbmt]

## 10. Open questions for the operator

- [ ] 10.1 Default number of optional extra builds per day (the design assumes 3)?
- [ ] 10.2 Should standing grants be offered for Cloudflare deploys at all, or only for workflow dispatch and promotions?
- [ ] 10.3 Does the download manifest belong to PR #650's change, or which change owns it?
- [ ] 10.4 Windows Hello signature padding: to be measured in 1888-e3yh
