## ADDED Requirements

### Requirement: Lean toolchain hosts are allowed as exact hosts

The `registries` tier SHALL allow `elan.lean-lang.org`,
`release.lean-lang.org`, `releases.lean-lang.org`, `reservoir.lean-lang.org`,
`cache.mathlib.org`, `mathlib4.lean-cache.cloud` and
`lakecache.blob.core.windows.net` (the cache hosts Mathlib v4.15.0 to v4.31.0
read) as exact hosts, without a
leading dot, so that a toolchain a project's `lean-toolchain` names, a channel elan resolves (`stable`, `beta`, `nightly`), a package Lake
resolves through its index, and Mathlib's prebuilt cache can be fetched while other `lean-lang.org` services
(for example `loogle.lean-lang.org`, a remote premise search) stay refused.
The GitHub hosts lake clones dependencies from SHALL stay in the `vcs` tier.
Operator decision 2026-12-19 (openspec change lean-forge-toolchain).

@trace spec:proxy-container, order:2959-c7x8

#### Scenario: a Mathlib cache fetch through the proxy

- **WHEN** `lake exe cache get` runs in the lean sibling with `HTTPS_PROXY` on port 3128
- **THEN** its requests to `cache.mathlib.org` are spliced through and the cache downloads

#### Scenario: remote premise search stays refused

- **WHEN** a request for `loogle.lean-lang.org` reaches port 3128
- **THEN** it is denied
