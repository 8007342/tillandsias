# Smoke e2e findings — v56.12.6.1 — linux (memo)

Verdict: PASS v56.12.6.1 on linux (in-place, non-destructive, standing approval 2026-12-06).

- Attest: refs/attest/smoke/linux/063122f5b37b365ab06876d32cdac4be394c0d9c (e84500bf4, verdict=pass, regime=linux-x86_64)
- 01-version.txt: "Tillandsias v56.12.6.1" (sha256 370b780114cf…, matches the attest SHA256SUMS)
- Credential: carried over; --cloud clone succeeded; sign-in flow not exercised (credential-step.txt sha256 bbe027f89cee…, matches)
- Relayed by the coordinator (macuahuitl) from the attesting host's report; the
  attest ref was read back on origin before this record was written.
