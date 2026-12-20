# Design — transparent-model-backends

## Who chooses an endpoint today

| Caller | How it finds a model | Uses the router? |
|---|---|---|
| Local Models chat lanes, `/v1/delegate` | `opencode-router.mjs`, one upstream (`TILLANDSIAS_LEMONADE_URL`) | yes |
| Index builds and `experts_retrieve` queries | `resolve_embed_pair` in `lib-embed-endpoint.sh`: asks each endpoint's `/models` and takes the first that lists the index's model | no |
| `expert-serve` | the pair the shell resolved, then `embed_model_for_endpoint` | no |

The second and third rows matter most here. Cloud-agent lanes start no router,
and they use Local Experts too. A table in the router alone would move no
embedding to the NPU.

## One rule, two readers

The rule is the one `resolve_embed_pair` already follows: **a model goes to the
backend that has it.** Both readers take the same two variables.

```
TILLANDSIAS_LEMONADE_URL   http://inference:13305/api/v1   (as today)
TILLANDSIAS_OPENVINO_URL   http://openvino:8000/v1         (set only when that container is up)
```

- **Router.** `/v1/embeddings` asks the OpenVINO backend whether it has the
  model. If so, the request goes there and Lemonade is asked nothing. If not, it
  goes to Lemonade as today.
- **Shell.** `TILLANDSIAS_OPENVINO_URL` is one more candidate in
  `resolve_embed_pair`, and `openvino` one more kind in `_embed_backend_kind`.
  `expert-serve` takes the pair the shell resolved, so it needs no change.

With the second variable unset, both behave exactly as today.

**Asking for a model.** OpenVINO Model Server documents `GET /v1/models/<id>`
for one model, not a list, so that is the question both readers ask. No list of
ids is configured anywhere.

**Nothing to merge for agents.** The router's `/v1/models` lists only its own
names (`auto`, the pinned lanes, the experts), never an upstream id. It stays
the same.

**Model ids.** An OpenVINO id ends in `-ov`. One named in
`TILLANDSIAS_EMBED_MODEL` is used only with that backend.

**Chat** stays with Lemonade. No chat model is proposed for this backend, and
adding one means extending the turn router's model selection.

## Residency and failure

Each backend keeps its own models. The router's residency guard, busy queue and
GPU-job displacement read Lemonade's `/health`; they apply to Lemonade's models
only. A request for an OpenVINO model skips them and never asks Lemonade to load
or unload anything.

- A backend that does not answer loses only its own models.
- A failed load on one backend sends nothing to the other.
- A request for a model whose backend is down gets `model-not-served:<id>`. It is
  not sent to Lemonade, whose own list does not have it.

## The container

`tillandsias-openvino`, on the enclave network only, alias `openvino`.

- `--device /dev/accel/accel0`, and no GPU device.
- The same confinement as `tillandsias-inference`: `--cap-drop=ALL`,
  `no-new-privileges`, non-root, read-only model volume. The image's own user is
  `ovms`.
- The node is world read-write on macuahuitl. Where it belongs to a group, add
  that group. Never widen the node's mode.
- It starts only when the host has an Intel NPU with its device node. The model
  is fetched by the existing host-side pull path, pinned by revision. The
  container has no outside network.
- No published port.

## One engine per index

The chunk store key is `sha256(model, prefix, dims, max_chars)`. The OpenVINO
embedder has its own model id, so it gets its own store, and vectors from two
engines never share one. Moving to the NPU is therefore a full rebuild, and so
is moving back. The old store stays on disk, so a host that loses its NPU
returns to the old index and does not mix them.

`.model` in the index names the embedder, and a query goes to the backend that
lists that id. When that backend is down, retrieval is lexical, as it is today
when the index's model is not served.

## What must be measured first

| Question | Why it is open |
|---|---|
| Does retrieval stay as good? | macuahuitl embeds with the 4B model today. The embedding models published for OpenVINO that fit are 0.6B. |
| What `max_length` can the NPU hold? | Shapes are static. The documented example uses 1000 tokens. Our chunks go up to 6000 characters, which can be more than that. A chunk that is cut silently is a defect, so the limit must cover the longest chunk or the chunk must be smaller. |
| How fast is a rebuild and one query? | Static shapes make a short query cost as much as a long one. |
| Does the server see the NPU in a rootless container with every capability dropped? | Not documented. |

Embeddings on an NPU are marked a **preview feature** by OpenVINO Model Server.
That is one more reason for the gate: the embedder changes on a host only if the
golden retrieval set scores no worse there than with the embedder it replaces.

## The reranker

Nothing in the retrieval path calls a reranker today, and the server documents
reranking on CPU and GPU only. So it is a separate step with its own proof:
first a probe that `bge-reranker-v2-m3` loads on the NPU and agrees with the CPU
on a sample, then a change to the pipeline that uses it and a measured gain on
the golden set. If the NPU cannot run it, the CPU of the same backend can.

## Spans

`router.decision` already has `provider`, which is always `lemonade` for a local
turn. For an embedding it now names the backend that served it, on the Experts
lane too. It is already in the curated schema and maps to
`gen_ai.provider.name`, so the split shows with no new field.
Embedding requests from the shell path carry no router span. Their backend is
recorded in the verdict `ok:embed-pair:<backend>:…` that exists today.

## Rollout

Dark, as every host change is: `TILLANDSIAS_OPENVINO=1` on the host starts the
container. Unset, no container starts and no variable is passed to a forge, so
there is one backend. A ledger row with a decision date records the flag.

## Alternatives

- **Only the router knows the table.** Leaves the embedder, the reason for this
  change, on the GPU (first section).
- **One proxy in front of both servers.** Every caller would see one URL, but it
  is a new always-on service that both engines depend on, so its failure takes
  down both.
- **Wait for an OpenVINO recipe in Lemonade.** None on Linux today and no date.
  If one comes, its models appear in Lemonade's list and the second backend can
  go away without any caller noticing.
