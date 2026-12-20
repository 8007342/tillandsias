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

## A backend on another host (order 3006-bqxi)

Draft. On 2026-12-20 the operator approved sharing resources with the Lean forge and asked for the hosts to be joined
through Cloudflare, where they are already signed in. The coordinator adds, from the operator: no SSH and no LAN port.
They then chose the relay Worker for now, with
Mesh and wider sharing later, and only the models API between routers. This design still needs their OK before it lands.

**First use.** The Lean forge runs on macuahuitl. doris serves it `Qwen4-35B-A3B-GGUF` and nothing else. doris has
61.6 GB of RAM and a Radeon 890M, which shares that RAM. No model is downloaded and no forge runs on doris.

### The path

```
forge on macuahuitl -> its router container ==> relay Worker <== doris's router container -> tray relay -> Lemonade
                       dials out                in the operator's  dials out                 exists today  loopback
                                                account
```

Enclaves connect through their routing containers. Both ends dial out, so no host opens a port, needs a firewall rule
or an administrator. A forge sees a peer's model as if it were in its own enclave.

The relay is one small Worker with one Durable Object (`cloud/fleet-relay`). Each router keeps one connection to it, and
the relay passes frames from one to the other. The two routers encrypt end to end with their own keys, so Cloudflare
carries text it cannot read. It does see which host talks to which, when, and how much.

The relay admits a host only after a one-time challenge that needs that host's private key. It holds the public keys
(`src/peers.json`, the same ones as `plan/fleet/peers/`) and no secret. With no key landed it admits nobody.

On doris the request then enters the path every local forge already uses, as one more lane of the tray's relay.

### What exists and what is new

| Part | State |
|---|---|
| Relay policy: fixed routes, approved models, caps, rebuilt headers | exists, `tillandsias-lemonade-relay` |
| From doris's enclave to its Lemonade | exists, the WSL relay, behind `TILLANDSIAS_LEMONADE_RELAY` |
| A key per host in its own Vault, and Noise XX pinned to `plan/fleet/peers/` | written on `work/1506-32k5` in October, never landed |
| A second backend in the router | exists for embeddings (#2679) |
| The relay Worker, `cloud/fleet-relay` | written with this design, not deployed |
| The link between two router containers, in `tillandsias-router-sidecar` | new |
| Router: a chat role may go to a peer, `TILLANDSIAS_FLEET_URL` | new; #2679 left chat on Lemonade |

### Who may connect

- Each host has its own key pair. The public half is a file in `plan/fleet/peers/`, landed by pull request. Both ends
  check the other's key before any request byte is read.
- **The Cloudflare sign-in is not checked on each connection.** The operator ruled on 2026-10-03 that the sign-ins
  decide who may *enrol*, and the pinned key decides who may *connect*, so an expired sign-in breaks nothing. That
  enrolment check (1548-ciq2) is not built. Until it is, the operator's review of the key file takes its place.
- Removing a key file ends that host's access at its next connection.
- Mutual TLS with pinned certificates would be as safe, and the 2026-10-03 ruling names certificates for services.
  Noise is proposed because its code and tests are written. One of the two, not both.

### What a peer may do

- The list of models offered to it, and chat completions on those. No load, unload, pull or configuration. The
  serving host declares how many requests it takes at once; the default is 1. Embeddings can be added when a host needs them; an index must keep one engine (BACKEND-4).
- **The serving host's own user comes first.** A peer's request never unloads a model, and it waits while a local
  lane or a GPU job needs the GPU. A peer that has to wait gets the busy answer the router already handles.
- The serving host uses its own settings. doris runs this model with a 65536-token context, which holds the 32768 asked
  for, so nothing is reloaded for a peer.
- **A closed connection ends the job on the serving host.** The Lean forge cancels turns, and a 16k-token answer that
  nobody reads would hold doris's GPU for many minutes.
- Prompts and answers are not logged. Each end records the peer, model, token counts and time.

### Which host gets a turn

A backend normally gets a request because only it has the model. Here both hosts have Qwen4, so the rule needs one more
line: **the local host serves a turn unless the role is assigned to a peer.** Different roles may name different hosts. For the
Lean forge, FAST goes to lenovinha, THINK goes to doris and every other role stays local. The caller chooses the role:
it tries FAST first and asks for THINK when Lean rejects the result. The router does not judge how hard a turn is.

If the peer is away or busy, the turn runs locally. If the link breaks after text has reached the agent, the turn ends
as an error the caller can retry. It is never passed off as a finished answer.

### Cloudflare

**The sign-in cannot create the relay.** Today's sign-in can read the account and run Workers Builds. It cannot create
a Worker or a tunnel. doris's tray reports that it is signed in; the limit is in what the sign-in asks for.

So the operator creates the Worker once, in the Cloudflare dashboard, connected to this repository. After that:

- updates deploy through Workers Builds, which the sign-in already covers;
- a host needs no Cloudflare credential to use the relay, only its own pinned key, so no sign-in gets more power.

| Alternative | Why not first |
|---|---|
| Cloudflare Tunnel | Needs tunnel and DNS rights on every host's sign-in, or a tunnel token copied to each host. It adds a daemon and a public hostname, and a plain request fails if the first byte takes over 125 seconds. It is the product made for this, so it is the fallback. |
| Mesh | The operator's choice for later. It needs a Zero Trust organisation, a token per host that today's sign-in cannot create, and a container with NET_ADMIN, the TUN device and SELinux separation off on every host. The encrypted link works over it unchanged. |
| A LAN port | Ruled out by the operator. |

**Limits on the free plan.** 13,000 GB-s a day, about 28 hours of active relay at 128 MB. Incoming messages count
towards 100,000 requests a day, so streamed text is sent in batches. The relay must use the hibernation API, or it is
charged for every hour a connection is open. Past a limit the link is down and turns run locally.

**Two decisions for the operator.**

- A ruling of 2026-10-03 keeps bulk data off Cloudflare. Model text is small, but this is an exception to it.
- Cloudflare's self-serve agreement forbids using the services "to provide a virtual private network or other similar
  proxy services" (2.2.1(j)). Whether a private relay between one person's own hosts counts is unclear.

### Finding each other

The relay URL and the peer keys are landed files, so a launch needs nothing typed. A router that starts with the flag on
dials the relay, names its project, and offers its models to the peers it has keys for. Every step done by hand in the
first run is logged with how to automate it, and that log is the input for this part.

### To measure before it is relied on

| Question | Why |
|---|---|
| How fast is a 16k-token answer on the 890M? | Measured on 2026-12-20 over 1,500 and 600 tokens: 17 and 16 tokens a second, so about 16 minutes. The relay policy allows 30. |
| How long until the first token of a long prompt? | Measured: 126 seconds for 26,586 tokens. The relay policy drops a stream that is silent for 120, so this limit must change or prompts must stay under about 20,000 tokens. |
| Is doris still usable meanwhile? | The GPU shares RAM with everything else on that host. |
| What does the relay add to each streamed token? | Two trips to Cloudflare instead of none. |
| Does a relay connection survive 30 minutes? | Cloudflare may restart an object; the limit is not documented. |

### Rollout

Two host-only flags, off by default, that only the operator turns on: one on doris to serve, naming the peer and the
model, and one on macuahuitl to use it. With either off, nothing listens, nothing dials and no variable reaches a forge.
A ledger row gives both a decision date.

## Alternatives

- **Only the router knows the table.** Leaves the embedder, the reason for this
  change, on the GPU (first section).
- **One proxy in front of both servers.** Every caller would see one URL, but it
  is a new always-on service that both engines depend on, so its failure takes
  down both.
- **Wait for an OpenVINO recipe in Lemonade.** None on Linux today and no date.
  If one comes, its models appear in Lemonade's list and the second backend can
  go away without any caller noticing.
