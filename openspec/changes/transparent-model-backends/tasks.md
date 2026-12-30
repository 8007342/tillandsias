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
