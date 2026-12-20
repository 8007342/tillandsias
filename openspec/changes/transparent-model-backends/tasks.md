# Tasks — transparent-model-backends

## 1. Approval
- [ ] 1.1 Operator OK for the image and the embedding model in proposal.md

## 2. Measure on macuahuitl, by hand
- [ ] 2.1 Read the image's package list, driver versions and licences
- [ ] 2.2 The server finds the NPU in a rootless container with all capabilities dropped
- [ ] 2.3 The largest `max_length` that loads, against the longest chunk in tokens
- [ ] 2.4 Golden retrieval set: the NPU embedder against today's embedder
- [ ] 2.5 Time for a full rebuild and for one query, and the GPU memory it frees

## 3. Routing (no new engine needed; tested with two stub servers)
- [x] 3.1 Router: an embedding goes to the backend that has the model, and the span's `provider` names it
- [x] 3.2 Lemonade's residency guard and busy queue are not asked about the other backend's model
- [x] 3.3 `resolve_embed_pair` and `_embed_backend_kind` know `openvino`
- [x] 3.4 With one backend, the request Lemonade gets is the same as before

## 4. The backend (after 1 and 2)
- [ ] 4.1 `tillandsias-openvino` behind `TILLANDSIAS_OPENVINO`, with a ledger row and a decision date
- [ ] 4.2 Model fetched by the host-side pull, pinned by revision
- [ ] 4.3 `npu_placement.rs`: the N row takes its signal from this backend
- [ ] 4.4 The index build refuses a chunk longer than the model's input

## 5. The reranker
- [ ] 5.1 Probe `bge-reranker-v2-m3` on the NPU against the CPU on a sample
- [ ] 5.2 Use it in retrieval, with the gain on the golden set

## 6. A backend on another host (order 3006-bqxi)
- [ ] 6.1 Operator OK for the design, the image's terms and the data exception
- [x] 6.2 On doris: time Qwen4-35B-A3B on a short and a long prompt (design.md has the numbers)
- [ ] 6.3 Bring `work/1506-32k5` up to date and land it; add the two hosts' public keys
- [ ] 6.4 Operator: one Mesh node per host and the two network policies
- [ ] 6.4a The node container, rootless, on one Linux host: it enrols and has a Mesh address after a restart
- [ ] 6.4b A hidden prompt that puts the node token in the host's Vault
- [ ] 6.4c The same container inside the WSL distro on doris
- [ ] 6.5 The link, serving side: a pinned peer, the relay policy, local user first. Flag off
- [ ] 6.6 The link, using side: `TILLANDSIAS_FLEET_URL` for the router. Flag off
- [ ] 6.7 A cancelled turn stops the generation on the serving host
- [ ] 6.8 Router: a role assigned to the peer goes there, and runs locally when the peer is away or busy
- [ ] 6.9 Live: one Lean proof turn on macuahuitl answered by doris, then lenovinha as a second host
- [ ] 6.10 A launch joins the Mesh and finds its peers with nothing typed, from the log of the first run
