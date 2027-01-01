# Tasks — forge-directory-and-agent-messaging

@trace order:3065-amsg

Nothing is filed until the operator answers `design.md` §12. Each task becomes
one packet, small enough to land alone (about 150 lines where possible). Each
names the output that is wrong or missing today, so its exit criterion fails
on today's code. Tasks in groups 1 to 4 need no Cloudflare access and no
operator answer except where marked.

## 1. Names and the local directory

- [ ] 1.1 Pure function `forge_name(project, agent, host, taken, genus_list)`
      in `crates/tillandsias-msg`. **Fails today:** no such function; the unit
      test for `lean-claude-macuahuitl`, the second-forge suffix and the
      exhausted-list refusal does not compile.
- [ ] 1.2 Commit the genus list file (content from open question 3; ships
      empty-refusing until answered). **Fails today:** the fixture reading the
      list finds no file.
- [ ] 1.3 The launch record and roster entry gain `name` and `agent`; the
      launcher exports the name. **Fails today:** `agents.yaml` written by the
      mover has no `name` key.
- [ ] 1.4 `msg whoami` prints the name beside the address. **Fails today:** it
      prints the address only.
- [ ] 1.5 `msg send --to <name>` resolves through the roster, with the
      unknown-name and ambiguous-name refusals. **Fails today:** a name is
      refused as a malformed address.

## 2. Replies are optional and bounded

- [ ] 2.1 Envelope fields `reply` and `depth`; `recv` prints
      `reply:not-expected|welcome`. **Fails today:** `recv` prints neither.
- [ ] 2.2 CLI refusals: reply-to-ack, unsolicited ACK, already-replied,
      thread-too-deep. **Fails today:** each of the four sends is queued.
- [ ] 2.3 The mover repeats 2.2 for envelopes written straight into an outbox.
      **Fails today:** the mover delivers a reply to an ACK-kind message.
- [ ] 2.4 Two-lane fixture: two scripted lanes that always reply stop within
      the depth bound. **Fails today:** the exchange runs until the fixture's
      own cap.

## 3. Durable broadcasts, retraction, eviction (one host)

- [ ] 3.1 Host-level standing-notice store with TTL sweep. **Fails today:** a
      forge started after a broadcast receives nothing.
- [ ] 3.2 Audience match on project, agent and host; `@project:` and
      `@agent:` groups. **Fails today:** both group names are refused as
      unknown.
- [ ] 3.3 Once-only delivery across a forge restart. **Fails today:** there is
      no later delivery at all (3.1); with 3.1 alone the restarted forge gets
      a second copy.
- [ ] 3.4 `msg retract` with the not-sender refusal, local removal, the
      `retracted:<id>` notice and `status` line. **Fails today:** `retract` is
      an unknown verb.
- [ ] 3.5 Tombstones block a late copy until TTL plus margin. **Fails today:**
      a copy written after removal is delivered.
- [ ] 3.6 Mailbox bounds, the sweep order, `mailbox-full`. **Fails today:** a
      mailbox accepts without bound.

## 4. Limits table, backoff, tool text

- [ ] 4.1 The limits table file and its reader; an unset value keeps its
      feature off. **Fails today:** no table; the reader test does not compile.
- [ ] 4.2 Per-lane rate limits in the CLI and the daemon, with
      `retry_after`. **Fails today:** 1,000 sends in a second are all queued.
- [ ] 4.3 One backoff function (full jitter, cap, `Retry-After`, attempt
      bound) with a seeded test. **Fails today:** no shared function.
- [ ] 4.4 Move the mover's redelivery and the direct-rung dial onto 4.3.
      **Fails today:** a source check finds each with its own wait rule.
- [ ] 4.5 `tools/list` renders limits into descriptions from the table, with
      a short form; the fixture fails on a number the table lacks. Needs the
      operator's wording (question 11). **Fails today:** descriptions carry no
      limit.
- [ ] 4.6 Every messaging tool result ends with a `budget:` line. **Fails
      today:** no result has one.

## 5. Key-values (one host)

- [ ] 5.1 `kv get|put|del|list` on the host store, project scope from the
      launch record, secret-shaped refusal. **Fails today:** `kv` is an
      unknown verb.
- [ ] 5.2 MCP tools `kv_*`. **Fails today:** `tools/list` has none.
- [ ] 5.3 The merge function (newest `at`, tie by host, tombstones) as a pure
      function with tests. **Fails today:** does not exist.

## 6. The store rung (needs questions 1, 2 and 7)

- [ ] 6.1 Check that the login's client can be granted the KV read and edit
      scopes; add them to the scope list against the fake. **Fails today:**
      the fake's recorded authorize request has no KV scope.
- [ ] 6.2 Re-read the KV limits pages, update the cheatsheet's
      `last_verified`, and record the value size limit. **Fails today:** the
      cheatsheet has no value-size row and is dated 2026-11-06.
- [ ] 6.3 A fake KV server for fixtures that counts reads, writes, deletes and
      lists, and can answer 429, a daily-limit error and stale reads.
      **Fails today:** no such fake.
- [ ] 6.4 Host document: canonical bytes, sign, verify against
      `plan/fleet/peers/`. **Fails today:** does not exist; the forged-document
      test cannot run.
- [ ] 6.5 Daemon writer: batch window, `stamp`, share accounting persisted
      across restart, stop at 80 %. **Fails today:** no store call is ever
      made.
- [ ] 6.6 Daemon reader: schedule with stagger, stamp doorbell, dedup, accept
      into mailboxes. **Fails today:** the two-host fixture leaves the message
      `pending`.
- [ ] 6.7 Acks through the store; `pending:via:kv` then `acked … via:kv`.
      **Fails today:** `status` never prints `via:kv`.
- [ ] 6.8 Directory publish and `msg agents --fleet` / `fleet_directory`.
      **Fails today:** `--fleet` is an unknown flag.
- [ ] 6.9 Broadcasts, tombstones and key-values in the document. **Fails
      today:** a retraction on host X leaves the copy on host Y.
- [ ] 6.10 Budget fixture: a simulated day of the planning fleet stays under
      the configured share on every meter, and fails above it. **Fails
      today:** no meter exists.

## 7. Lanes and security

- [ ] 7.1 One fixture that runs the registration block of the Codex,
      Antigravity, OpenCode, Claude and LocalModel entrypoints against a stub
      and requires the tools in each, and five lanes found. **Fails today:**
      `fleet_directory` is in none.
- [ ] 7.2 Fill the gaps 7.1 finds, one entrypoint per packet. **Fails today:**
      per 7.1.
- [ ] 7.3 Small-context profile keeps `msg_send` and `msg_recv` in short form
      (question 9). **Fails today:** the profile's kept-tools list names
      neither.
- [ ] 7.4 Litmus: no Cloudflare token, signing key, GitHub token or
      `HF_TOKEN` in any forge's environment, mounts or lane directory with the
      store rung on. **Fails today:** the litmus does not exist; land it
      before 6.5, and prove it fails on a fixture forge that has a planted
      variable.

## 8. OpenTelemetry (needs question 10 for export only)

- [ ] 8.1 Span and metric names and the attribute allow-list as one table.
      **Fails today:** no table.
- [ ] 8.2 Emit spans for send, deliver and recv to a capturing exporter;
      continue `traceparent`. **Fails today:** the exporter captures nothing.
- [ ] 8.3 Metrics for counts, queue-to-ack time by rung, retries and store
      calls. **Fails today:** none emitted.
- [ ] 8.4 Fixture: a marker string in a body appears in no attribute; an
      attribute outside the allow-list fails. **Fails today:** nothing to
      inspect (8.2).
- [ ] 8.5 OTLP export behind configuration, off by default. **Fails today:**
      no exporter.
