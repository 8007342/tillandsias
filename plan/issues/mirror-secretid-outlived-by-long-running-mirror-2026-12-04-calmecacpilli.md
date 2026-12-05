# Mirror SecretID expires under a long-running mirror; pushes rejected for ~3 days

- Host: calmecacpilli (Linux, Silverblue). Project: escriba. Reported 2026-12-04.
- Spec: `openspec/specs/git-mirror-service/spec.md` → "Mirror AppRole credential
  never outlives its container unattended" (new).

## Evidence
- `tillandsias-git-escriba` StartedAt 2026-11-28T20:42Z, up 6 days.
- First Agent failure 2026-12-01T19:23:33Z: `PUT /v1/auth/approle/login` →
  400 "invalid role or secret ID" (~48h SecretID TTL + 22.7h token lifetime).
- Vault: "login attempts exceeded, user is locked out: request_path=auth/approle/login"
  repeating; relay rejected every push ("Vault Agent token is expired or unavailable").
- `tillandsias --ensure-enclave` returned `ok:enclave-ensured:proxy=running`
  and left the dead mirror untouched.
- `tillandsias --log-enclave` (named in peer guidance) does not exist in this build.

## Root cause
Order 828-k3mq fixed *destroying* a live mirror's SecretID, but the role's fixed
48h SecretID TTL is a second clock nothing rotates. Mirrors live as long as their
forges, so any mirror older than ~72h is guaranteed to lose auth.

## Work
1. Host-side rotation: recreate the mirror with fresh AppRole material once
   SecretID age >= TTL - token max_ttl (spec scenario 1).
2. `--ensure-enclave` / tray tick / lane launch: repair `agent-unauthenticated`
   mirrors instead of reporting ok (scenario 2), including lockout wait.
3. Cap Agent re-login attempts below Vault's lockout threshold (scenario 3).
4. Litmus: fake-clock test that a mirror older than 72h still relays a push.

## Manual recovery used
Forge refs were bundled out of the forge container and pushed to GitHub from
the host's `gh` credentials (integration, work/device-fixes, work/audit-fluid).
