# Proposal — linux-host-lemonade-relay

Packet: `2609-kncz`. Related: `2456-lrly` (the Windows relay), `2555-xx2m`
(the enclave Lemonade lane), `2568-ghcn` (load admission), `2574-lmrc`
(the per-host role map), `2585-lmpl` (host-side preload).

## Why

Operator direction, 2026-12-05, relayed by the coordinator (macuahuitl-fedora):

- On Linux, Lemonade App Server replaces the plain ollama container.
- For now, the bare-metal lemond on macuahuitl (2026.50.5, a system service,
  listening on the host loopback port 13305) is what makes Local Models work.
  It stays there until it can run inside a podman container behind the enclave
  proxy.
- macuahuitl has 64 GB RAM, a strong CPU with an NPU, and a 24 GB GPU. All of
  it is offered transparently to the launched harness, pre-wired, so a suite of
  local models can run at the same time.
- The coordinator has set `models_dir=/srv/fastbuild/lemonade/models` (raid0),
  `ctx_size=32768` (the 2557 finding behind #1880/#1904) and
  `max_loaded_models=4` on that host.
- The Linux lane has the same shape as macOS and Windows and keeps relay
  ruling (b): the relay refuses `/load`, `/unload`, `/pull` and `/delete`.

It also works around a measured blocker. On memo, v56.12.5.1's enclave Lemonade
cannot load any model: lemond's own downloader fails certificate verification
(CURL 60) when it fetches llama-server from GitHub through the enclave proxy,
and it ignores `SSL_CERT_FILE` and `CURL_CA_BUNDLE` (recorded on 2555-xx2m).
A host lemond installs its backends directly and is not affected.

The operator rulings from 2555-xx2m still hold:

- Forges reach a model server only through a socket channel the tray controls.
  The host lemond is never published to the enclave and never named to a forge.
- Addresses are names. The tray dials `localhost:13305`; no user-facing default
  names `127.0.0.1`.
- Pi and OhMyPi stay local-only. Only OpenCode has the hybrid router.

## What changes

1. **The relay core moves to a shared crate.** It is currently in
   `tillandsias-windows-tray/src/lemonade_relay.rs` and is already
   platform-neutral: the allowlist, approved models, header rebuild, caps and
   lane credentials. Only `hv` (the hvsocket dial) stays in the Windows tray.
   Linux and Windows then enforce one policy from one place.
2. **On Linux the tray is the relay's host end, in-process.** The guest half
   (`lemonade_lane.rs`) already gives each forge its own forwarder (socat on
   the forge's own loopback port 13305) and a private unix socket. On Linux
   there is no VM: the tray accepts on that socket, attaches the lane
   credential itself, and runs the shared relay core against `localhost:13305`.
   There is no vsock and no dial.
3. **Host mode is chosen, not assumed.** The Linux tray serves the host lemond
   when an opt-in is set and `GET localhost:13305/api/v1/health` answers.
   Otherwise nothing changes: the enclave inference container, as today.
4. **In host mode the inference container is not started.** Lemonade replaces
   it: chat, embeddings (Local Experts' L1 retrieval) and the forge routers all
   go through the relay. Forges receive the relay env the Windows lane already
   uses (`TILLANDSIAS_LEMONADE_TRANSPORT=relay`), so the forge side
   (`local_experts_backend_env`, `opencode-router.mjs`) changes nothing.
5. **The relay answers "busy, try again".** Lemonade loads a model implicitly
   on the first request that names it, which `/load` being refused does not
   prevent. Before forwarding a request for a model that is not resident, the
   relay asks `load_admission` (2568-ghcn). If the answer is Busy, it returns
   503 with `Retry-After` and the reason. That is the operator's rate-limit
   with backoff and resource-busy ruling (2026-12-04), applied at the one
   choke point every forge shares.
6. **The tray's GPU tools read the host lemond.** `gpu.status`,
   `gpu.unload_model`, `gpu.load_advice` and `gpu.forecast` use a
   `HostLemonade` engine (HTTP to `localhost:13305`) instead of
   `ContainerLemonade` (`podman exec`). Unloading stays host-only.
7. **Host-side preload of the role set.** The tray preloads the Linux role map
   (`images/default/local-models-roles.json`, profile `linux`) itself, as
   2585-lmpl does on Windows, within `max_loaded_models`, so forges find their
   models resident and never need `/load`.

## Not in this change

- Running lemond inside a podman container behind the enclave proxy. That is the
  operator's eventual target, and it needs the llama-server install fix recorded
  on 2555-xx2m.
- Which models make up macuahuitl's suite, and where each one runs (GPU, NPU or
  CPU). This is measured per host and recorded in the role map and in
  `forecast_table.toml`; it is not guessed.
- Any change to the tray menu. That needs the operator's approval (2501-rmlm).
