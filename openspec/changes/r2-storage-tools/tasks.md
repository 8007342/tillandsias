# Tasks — r2-storage-tools

Design row: 3122-u8ks.

- [x] 1. Operator: build it, one host first (2026-12-31)
- [ ] 2. The shared gate [3124-ys7n]
- [ ] 3. Ledger rules and the tools without `evict`, on the one-host `Store`, against a local stand-in; no credential in any result, log or error [3124-twya]
- [ ] 4. `evict` as a dry run: both pin lists, `state/operator-notes.jsonl`, the policy in Git
- [ ] 5. Measure on a test bucket: wrong sha256, lateness of analytics (needs decision 6)
- [ ] 6. Real eviction (needs decision 4 and a trial list the operator has read)
- [ ] 7. The gateway, when a second computer uploads
