# Tasks — linux-host-lemonade-relay [2609-kncz]

## 1. Shared relay core

- [ ] 1.1 Move the platform-neutral half of `tillandsias-windows-tray/src/lemonade_relay.rs` (routes, policy, approved models, header rebuild, caps, lane registry) and its tests into a shared crate; the Windows tray keeps `hv` and calls the core (coordinate with doris-windows; cross-check with `--target x86_64-pc-windows-gnu`)
- [ ] 1.2 Make the upstream a constructor argument; Linux passes `localhost:13305` and refuses a non-loopback resolution

## 2. Linux host end

- [ ] 2.1 Host-mode decision: opt-in `TILLANDSIAS_LEMONADE_HOST=1` plus a loopback `/api/v1/health` answer; reported in `--status-check`
- [ ] 2.2 `linux_relay`: accept on each forge's lane socket (from `lemonade_lane.rs`), attach the lane credential in-process, serve the shared core
- [ ] 2.3 Forge env in host mode: the existing relay pair (`TILLANDSIAS_LEMONADE_URL` on the forge loopback, `TILLANDSIAS_LEMONADE_TRANSPORT=relay`); `forge_lemonade_url_for` returns None
- [ ] 2.4 Host mode skips the inference container in the launch plan

## 3. Busy, try again

- [ ] 3.1 Before forwarding a request for an unresident model, ask `load_admission`; Busy → 503, `Retry-After`, a JSON reason
- [ ] 3.2 Tell doris-windows the 503 shape for `opencode-router.mjs` (it is already retryable)

## 4. Tray tools and preload

- [ ] 4.1 `HostLemonade` engine for `gpu.status`, `gpu.unload_model`, `gpu.load_advice`, `gpu.forecast`; unload stays host-only
- [ ] 4.2 Host-side preload of the `linux` role set within `max_loaded_models` (Linux twin of 2585-lmpl)

## 5. macuahuitl measurements (on macuahuitl, one model at a time)

- [ ] 5.1 Load time, tok/s, resident memory and device for each role candidate on GPU, NPU and CPU; add rows to `forecast_table.toml` under its GPU PCI id
- [ ] 5.2 Role map `linux` entry for the macuahuitl class; operator picks placement

## 6. Litmus

- [ ] 6.1 Static and fixture arms listed in design.md "Tests and litmus"
- [ ] 6.2 Live: two forges, two models at once; a third past the floor is Busy then admitted

## 7. The router in the Lemonade container owns the model lifecycle (operator, 2026-12-05)

- [ ] 7.1 Agree with doris-windows how the router moves into the Lemonade container (reuse `opencode-router.mjs` beside lemond, or rewrite)
- [ ] 7.2 lemond binds only the container loopback; the router is the only enclave and relay face and the only client allowed `/load`, `/pull`, `/unload` and `/delete`
- [ ] 7.3 Warm tiny model: measure the candidates per host class; pin one resident; it serves both routing decisions and Local Experts
- [ ] 7.4 Router manifest (role to model, digest, host class), versioned with the router
- [ ] 7.5 Background auto-download and auto-update against the manifest, checked by digest, never blocking a prompt
- [ ] 7.6 Disk eviction policy within a per-host budget (unnamed, then superseded, then LRU non-role); never the warm model or current roles
- [ ] 7.7 Persistence test: the model store survives a forge restart, a tray restart and a Tillandsias upgrade

## 8. Warm model selection and re-measurement (operator, 2026-12-05)

- [ ] 8.1 Fixed scorecard: routing accuracy on a labelled prompt set, spec-rung1 and recall@5, first-token latency, tok/s, resident memory, watts; per device in the order NPU, iGPU, GPU, CPU; the NPU bar is set against the iGPU on the same host
- [ ] 8.2 Measure Lemonade's NPU backends on Linux (memo XDNA, macuahuitl); record whether they work
- [ ] 8.3 Weekly re-measurement job per host class (new revisions only, bench rules); it files a table and a manifest-proposal PR; monthly after 4 stable weeks; a new upstream release resets it to weekly
- [ ] 8.4 Router context: L1 Tillandsias and Forge corpus, live resources and model inventory (sizes, downloaded or not, usage), and the checked-out project's markers and index; route on prompt, project and resources
