# Tasks — local-resource-arbiter

@trace order:3073-rarb

No packet is filed by this change. Each task is small (about 150 lines where
possible), lands by itself, and names an exit criterion that **fails on
today's code**. Order matters in two places: section 1 (the fix) comes first,
and section 2 (telemetry) lands before any policy in section 5.

Symbols are in `crates/tillandsias-headless/src` unless named.

## 0. Rulings

- [ ] 0.1 The operator answers `design.md` §13, questions 1 to 10. Sections
      1, 2 and 3 need none of them. Section 5 needs 1, 2, 3 and 7. Section 6
      needs 6 and 10. Section 7 needs 9. Section 8 needs 4 and 5.
- [ ] 0.2 memo answers question 11.
- [ ] 0.3 The operator approves the wording of every line marked DRAFT
      before the task that ships it.

## 1. A queued studio ticket waits (fact 5)

- [ ] 1.1 `studio_jobs::queue_with`: a runner error that starts with
      `runtime_busy:` leaves the ticket `waiting`, with the reason and
      `retry_after_s`, and the job is tried again; any other error is
      `failed` as now.
      **Fails today:** a test whose runner answers `runtime_busy: …
      retry_after_s=60` once and then succeeds ends with the ticket `failed`.
- [ ] 1.2 A waiting ticket is woken when `toolchain_exec::OneShotReservation`
      is dropped, and otherwise re-checked no sooner than its retry time,
      doubling to the cap.
      **Fails today:** in a test with a held reservation and a frozen clock,
      dropping the reservation runs nothing; there is no waiter to wake.
- [ ] 1.3 `studio.job_status` reports `waiting`; a ticket left `waiting` by a
      process that ended is `failed: interrupted`, as `queued` and `running`
      are.
      **Fails today:** `studio_jobs::status_with` never returns `waiting`.
- [ ] 1.4 Reproduce fact 5 in a test: one running studio job, one declared
      service, a second ticket. Record which test of
      `toolchain_exec::one_shot_fits` refused, and why the ticket reached RAM
      admission before its GPU turn.
      **Fails today:** no test holds two studio jobs and a service
      reservation at once; the cause in `design.md` §15 is unverified.
- [ ] 1.5 Descriptions of `studio.queue_workflow` and `studio.job_status`
      name the `waiting` state (DRAFT wording, task 0.3).
      **Fails today:** a fixture reading `studio_jobs::status_descriptor`
      finds no `waiting`.

## 2. Telemetry first

- [ ] 2.1 `tillandsias-metrics::curated`: kinds `arbiter.model.load` and
      `arbiter.model.unload` with their allowlists.
      **Fails today:** `curated::schema_for("arbiter.model.load")` is `None`
      and the event is refused `UnknownKind`.
- [ ] 2.2 Emit them from the paths that exist: the unloads of
      `gpu_queue::Arbiter` (`admit`, `unload_model_as`) and the loads of
      `lemonade_role_preload`, with duration and memory before and after.
      **Fails today:** a test with a recording sink sees zero events after
      an unload through a fake engine.
- [ ] 2.3 Kind `arbiter.admission`, emitted by the studio's GPU wait and RAM
      admission in `studio_tool::call` (class, outcome, wait, reason).
      **Fails today:** the `runtime_busy` test of 3042-ramx records no event.
- [ ] 2.4 Roll-up of throughput by model and `ctx_size` from
      `router.decision` (`tok_s_x100`, `ctx`).
      **Fails today:** `curated_rollup` has no row keyed by model and
      context; two fixture spans at 8192 and 32768 fold into one figure.
- [ ] 2.5 Privacy fixture: each new kind is accepted with its allowed fields
      and refused with a `prompt` field, a path-shaped token and an unknown
      field.
      **Fails today:** the first half fails; the kinds do not exist.
- [ ] 2.6 `forecast_table.toml` gains a context column; `forecast` reads it.
      Rows are added only from a recorded measurement with its source.
      **Fails today:** a row has no context key, so for a fixture table with
      one model at two contexts `gpu.forecast` cannot answer two speeds.
- [ ] 2.7 Record throughput for a model called without the forge router.
      Probe first: which timing fields the engine returns.
      **Fails today:** after a direct chat call to a fake engine that
      returns timings, the roll-up has no row for the model.
- [ ] 2.8 Studio time per image by workflow digest and step count.
      **Fails today:** `studio_tool::call`'s stage marks reach no metric; a
      recording sink sees nothing after a stub run.

## 3. The ledger and the lease, dark

Behind a host-only flag until section 5. No behaviour changes for a host
that does not set it.

- [ ] 3.1 A pure lease ledger: request, grant, queue, renew, release, expire
      and holder-gone as a state machine over a clock, saved atomically
      beside the studio tickets.
      **Fails today:** the fixture that replays "grant, tray restart, read"
      has no ledger file to read.
- [ ] 3.2 The baseline record and a pure reconcile planner: baseline,
      residents and active leases in; ordered unloads and loads out.
      **Fails today:** the planner fixture's "lease ended, model missing"
      case yields no action; no planner exists.
- [ ] 3.3 `gpu_queue::LemonadeEngine` gains `load` with a required
      `ctx_size` (`POST /api/v1/load`, `model_name`, `ctx_size`).
      **Fails today:** the trait has `health` and `unload` only; a recording
      fake cannot observe a load.
- [ ] 3.4 The context sizing function: prompt tokens, reply tokens, margin
      and the model's limit in; a step out.
      **Fails today:** the fixture case "1,000 + 8,000" has no function to
      call; a load by hand uses the engine's default of 32768.
- [ ] 3.5 `gpu.lease_request`, `gpu.lease_renew`, `gpu.lease_release` on the
      tool socket, dispatched by lane, with DRAFT descriptions (task 0.3).
      **Fails today:** `tools/list` on a lane socket names none of them.
- [ ] 3.6 `gpu.status` carries `leases` (own leases; others as counts by
      class) and stays within its 1024-token size test.
      **Fails today:** the answer has no `leases` key.
- [ ] 3.7 Kinds `arbiter.lease` and `arbiter.restore`, emitted by the
      ledger.
      **Fails today:** both kinds are refused `UnknownKind`.
- [ ] 3.8 `gpu.unload_model`'s `host_only` refusal names
      `gpu.lease_request`.
      **Fails today:** the refusal text of `Arbiter::unload_model_as` does
      not mention it.

## 4. Restore is guaranteed (fact 7)

- [ ] 4.1 Lane teardown ends that lane's leases and reconciles.
      **Fails today:** in a fixture, stopping a lane with a granted lease
      leaves the fake engine without the displaced model.
- [ ] 4.2 Reconcile at tray start from the ledger: expired or orphaned
      leases end; a live one continues.
      **Fails today:** the "killed mid-window, holder gone, restart" fixture
      ends with the displaced model still absent.
- [ ] 4.3 A failed restore load is retried with the existing backoff and
      shown in `gpu.status`.
      **Fails today:** no status field reports a pending restore.
- [ ] 4.4 `gpu.status` reports standing swap, total and free; admission
      queues with `swap_short`.
      **Fails today:** the `memory` block has no swap figure; a fixture host
      with 0 swap free is admitted on RAM alone.
- [ ] 4.5 Restore keeps a profile model's context: a restored load carries a
      `ctx_size` no smaller than its `param_set`'s.
      **Fails today:** nothing restores, so the recording fake sees no load
      to check.

## 5. Policy: queue, classes, fairness

Needs section 2 recording on the host, and task 0.1.

- [ ] 5.1 The policy file beside `job_classes.toml`: every value with its
      basis (`ratified`, `measured` or `proposed`).
      **Fails today:** the loader fixture finds no file.
- [ ] 5.2 Lease admission answers `queued` with position and retry time, and
      grants on the event that frees the room.
      **Fails today:** with the flag set, a second request while one is
      granted has no queue to enter.
- [ ] 5.3 Classes: a waiting higher class turns the holder's renewal into
      `ends_at_deadline`, and the grant happens at the job boundary.
      **Fails today:** the fixture "proof during render" renews the render.
- [ ] 5.4 Fairness: `starve_after` and `fair_window`.
      **Fails today:** the fixture "proofs back to back, render waiting"
      never grants the render.
- [ ] 5.5 A request that could never fit is `refused` with
      `does_not_fit_host` and is not queued.
      **Fails today:** the fixture floor host queues it, or has nothing to
      ask.

## 6. The studio through leases

- [ ] 6.1 A studio job takes a render lease when the caller holds none; the
      lease ends with the job.
      **Fails today:** after a stub studio run the ledger is empty.
- [ ] 6.2 Room on a card of any size: the arbiter, not the under-16-GiB pass
      of `gpu_queue::Arbiter`, displaces Lemonade residents for the job and
      restores them.
      **Fails today:** with a 24 GiB fixture card and a full GPU, a studio
      job runs with the residents still loaded and nothing is restored.
- [ ] 6.3 A lease's own turn or image is never cut: end requests wait for
      the engine's job boundary.
      **Fails today:** no boundary signal reaches the ledger; the fixture's
      end request has nothing to wait on.

## 7. The front and small hosts

Blocked until `local-models-bonsai-passthrough` lands and its questions are
answered.

- [ ] 7.1 The front is in the baseline; the room offered to a lease subtracts
      its measured figure.
      **Fails today:** no profile names a front and the planner fixture's
      "lease would displace the front" case has no front to protect.
- [ ] 7.2 The Local Router requests the lease on pass-through and releases it
      after the dwell time (owner: memo).
      **Fails today:** the stub host records zero lease requests when a
      passed turn names a model that is not resident.
- [ ] 7.3 The front's sentences while a lease is queued or loading, and the
      low-RAM sentence (DRAFT wording, task 0.3).
      **Fails today:** the lane's transcript fixture shows no line between
      the user's turn and the larger model's answer.
- [ ] 7.4 `gpu.status` says which lease kinds the host can ever grant.
      **Fails today:** the answer has no such field on any fixture host.

## 8. Advisory policy from telemetry (later)

Needs question 5 and at least two weeks of section 2's roll-ups.

- [ ] 8.1 Proposal records: parameter, values, evidence rows, expected
      effect, expiry; counted in `gpu.status`.
      **Fails today:** no record type and no count.
- [ ] 8.2 A local model writes proposals from roll-ups only; a proposal with
      no evidence is refused.
      **Fails today:** nothing reads the roll-ups for this purpose.
- [ ] 8.3 A fixture proves a proposal leaves the policy file byte for byte
      unchanged.
      **Fails today:** there is no proposal path to test.

## 9. Acceptance

- [ ] 9.1 Replay the 2026-12-23 trace on the coordinator host with **no
      agent on the host**: a forge agent leases a judge model (sized
      context), then a render window, with a proof request arriving
      mid-render; the forge is killed once mid-lease. Pass when every model
      of the baseline is resident at the end, the spans of the telemetry
      capability exist for each step, and no ticket ended `failed` for
      `runtime_busy`.
      **Fails today:** every step needs the coordinator to unload and
      restore by hand.
- [ ] 9.2 The same on one floor-tier host: the front answers, a studio
      request is refused `does_not_fit_host`, nothing is queued.
      **Fails today:** no host reports a front or a lease.
