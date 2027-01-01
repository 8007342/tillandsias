# Smoke e2e findings: v56.12.27.1, 2026-12-28, macOS, tlatoanis-macbook-air

- run_start: 2026-12-28T05:35:58Z
- evidence_dir: target/smoke-e2e   (previous runs archived under _archived-20261228t053558z/)
- forge_lane_outcome: one-turn forge lane answered (SMOKE-AGENT-OK, rc=0) past the credential guard; no /meta-orchestration cycle was run
- signature_verification: cosign:verified:1/1

**Verdict: PASS** for the in-place (non-destructive) lane. Nothing was reset. Upgraded from a local dev build, 56.12.25.1+built.56.12.26.

| Step | Result |
|---|---|
| 1 install | install_exit=0; installer and tarball sha256 match SHA256SUMS-macos; `56.12.27.1 (git 68b1c91fd)` |
| 1s signature | the tarball verifies; Tillandsias.dmg was also checked by hand: signature, sha256 and `hdiutil verify` good |
| 3 ready | tray ready 84 s after launch; provision_exit=0, provisioned=true, staged guest matches the bundle |
| 4 forge lane | OpenCode answered, rc=0; step 277 s including the tray quit and reopen |
| extra: Local Models | three unattended runs on Bonsai-8B-gguf through host Lemonade 2026.52.0; no OOM kill in the first run (not counted in the other two) |

Local Models runs, `--exec-guest` against the published build:

| Prompt | Exit | Seconds | Lowest guest MB | Answer |
|---|---|---|---|---|
| three sentences, end with "DONE." | 0 | 232 | 729 | refused the question (3114-i2hm) |
| "Give me a quick orientation of this project." | 4 | 419 | 1706 | real project facts |
| the same | 4 | 492 | 1787 | real project facts |

Exit 4 is the supervisor's cap of 5 continuations when an unattended run never ends on DONE; that prompt did not ask for it.

## Ledger claims

- EXERCISED: first macOS asset built on macos-15-intel installs and runs on Apple Silicon (#2815, closes 3095-ce5n); Local Models on a 16 GB Mac with the relay on by default (#2262).
- NOT CHECKED: messaging presence (#2814, #2817, #2818), crash-salvage on a signal (#2819), Claude resume.md (#2786), Lean tools, imagegen scratch volume (#2820), the sign-in flow, a clean-room install.

## Findings

- 3114-fhqp: the macOS release job took 2h18m; 75 minutes of it was Homebrew compiling cmake and zig from source.
- 3114-i2hm: project_answer refuses a plain orientation question on this repository, and the local model repeats the refusal.
