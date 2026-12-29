---
tags: [opencode, retry, timeout, local-models, router, lemonade]
languages: [javascript, json]
since: 2026-12-14
last_verified: 2026-12-14
sources:
  - https://github.com/anomalyco/opencode/blob/v2.5.1/packages/core/src/model-retry.ts
  - https://github.com/anomalyco/opencode/blob/v2.5.1/packages/core/src/session/runner/retry.ts
  - https://github.com/anomalyco/opencode/blob/v2.5.1/packages/ai/src/provider-error.ts
  - https://github.com/anomalyco/opencode/blob/v2.5.1/packages/ai/src/schema/errors.ts
  - https://github.com/anomalyco/opencode/blob/v2.5.1/packages/core/src/v1/config/provider.ts
authority: high
status: current
tier: bundled
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: false
---
# OpenCode: provider retry and timeout

@trace order:2865-85zs, spec:inference-policy-router

Use this when a provider OpenCode talks to (the forge's Local Models router,
`images/default/opencode-router.mjs`) has to make OpenCode wait and retry
instead of ending the turn.

## Provenance

Read from the opencode source at release tag **v2.5.1** (commit `d98c6c1`,
the latest release on 2026-12-14). The forge does not pin a version: it
installs upstream's latest release at launch, verified against the published
digest, with a last-good rollback (2027-e2cf). Re-read these files when the
installed major version changes.

## What OpenCode retries (v2.5.1)

- **Classification** (`packages/ai/src/provider-error.ts`): HTTP **429** is a
  `RateLimitError`; HTTP **408, 409 and any status >= 500** is a
  `ProviderInternalError`. Both carry `retryAfterMs` from the response's
  retry-after headers. `AIError.isRetryable` is true for both
  (`packages/ai/src/schema/errors.ts`).
- **Not retried**: 401/403 (`AuthenticationError`), 402 or a 429 whose text
  matches the quota pattern (`QuotaExceededError`: "quota exceeded",
  "usage limit", "insufficient balance", ...). Keep a busy message away from
  those words.
- **An HTTP 200 is never retried**, whatever its text says: it is a finished
  turn. That is why the router's old fail-soft "resource busy, try again"
  assistant turn stopped long sessions.
- **Schedule** (`packages/core/src/model-retry.ts`): exponential from 2 s,
  capped at 10 s per gap, at most 10 retries, jittered (about 84 s in all).
  Each gap is `max(schedule delay, Retry-After)`, and Retry-After is capped
  at 15 minutes (`RETRY_AFTER_MAX`). A timed-out attempt counts against
  `MAX_TIMEOUT_RETRIES = 3`. A host with no network path (ENOTFOUND,
  EHOSTUNREACH, ...) retries on its own budget for up to an hour.
- **Session loop** (`packages/core/src/session/runner/retry.ts`): publishes a
  `RetryScheduled` event with the delay, sleeps, and re-sends the turn.

## Provider timeout

`provider.<id>.options` accepts (`packages/core/src/v1/config/provider.ts`):

| key | type | meaning |
|---|---|---|
| `timeout` | positive int ms, or `false` | the whole request; `false` disables it |
| `headerTimeout` | positive int ms, or `false` | time to the response headers |
| `chunkTimeout` | positive int ms | longest gap between streamed SSE chunks |

The forge sets `"timeout": 1800000` (30 min) on the `lemonade-router`
provider in `images/default/config-overlay/opencode/config.json`, so a slow
local generation is not cut short.

## How the router uses this

- A **transient** failure (busy after the router's own 2/4/8/16 s back-off,
  Lemonade unreachable or the connection reset, the host relay busy) answers
  **503**, or **429** when the host rate-limited, with `Retry-After: 30` (or
  the host's own value) and an OpenAI-shaped `{"error": {...}}` body.
  OpenCode then retries it on the schedule above.
- A **permanent** refusal (no capable model, over the token budget, host 403)
  stays a 200 assistant turn that explains it. Retrying cannot fix it.
- The Experts lane is unchanged (`refuseExpert()` / typed 502).

Pinned by `scripts/lua/test-router-transient-retry.lua`.
