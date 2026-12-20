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
through Cloudflare, where they are already signed in. The coordinator relays the rest from the operator: no SSH, no LAN port, and Cloudflare Mesh as the transport, for the
models API between routers and nothing else. This design still needs the operator's OK before it lands.

**First use.** The Lean forge runs on macuahuitl. doris serves it `Qwen4-35B-A3B-GGUF` and nothing else. doris has
61.6 GB of RAM and a Radeon 890M, which shares that RAM. No model is downloaded and no forge runs on doris.

### The path

```
forge on macuahuitl -> its router -> link ==> Cloudflare Mesh ==> link -> doris's tray relay -> Lemonade
                                     in the Mesh node's           in the Mesh node's  exists today  loopback
                                     network namespace            network namespace
```

Each host runs two new containers:

- **`tillandsias-mesh`**: Cloudflare's node (`cloudflare/mesh`, pinned by digest). It has its own network namespace, with
  a way out through `tillandsias-egress` and no connection to the enclave network.
- **`tillandsias-fleet-link`**: our program, in the node's network namespace. It listens on the Mesh address on one port,
  48650, and dials the same port on the peers. It reaches the enclave only through a unix socket, the way a forge's
  Lemonade forwarder does today.

So the node, which holds extra capabilities, has no route into the enclave, and the enclave has no route onto the Mesh.
The router reaches a peer's models through the link and nothing else. A forge sees them as if they were in its own
enclave.

On doris the request then enters the path every local forge already uses, as one more lane of the tray's relay.

### What exists and what is new

| Part | State |
|---|---|
| Relay policy: fixed routes, approved models, caps, rebuilt headers | exists, `tillandsias-lemonade-relay` |
| From doris's enclave to its Lemonade | exists, the WSL relay, behind `TILLANDSIAS_LEMONADE_RELAY` |
| A key per host in its own Vault, and Noise XX pinned to `plan/fleet/peers/` | written on `work/1506-32k5` in October, never landed |
| A second backend in the router | exists for embeddings (#2679) |
| A Cloudflare client in a rootless container | measured up to enrolment in October (1506-euvq), with the older package |
| `tillandsias-mesh`, the node container | new |
| `tillandsias-fleet-link`, the link program | new |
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
  serving host declares how many requests it takes at once; the default is 1. Embeddings can be added when a host needs
  them; an index must keep one engine (BACKEND-4).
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

### Cloudflare Mesh

**The node container.** Cloudflare documents it for Docker and Kubernetes, not for podman or rootless use. Its guide asks
for `NET_ADMIN`, `NET_RAW`, `/dev/net/tun`, a state volume at `/var/lib/cloudflare-warp` and IP forwarding. This design
differs in three ways:

- **No IP forwarding and `SRCNAT_ENABLED=false`.** Forwarding is for a node that routes to other machines. Ours must not.
- **Every other capability is dropped**, with `no-new-privileges` and a read-only root if the image allows it.
- **SELinux:** in October the TUN device opened only with `label=disable`. That turns off SELinux separation for this
  container, which is one more reason to keep it out of the enclave.

**The token.** The operator creates one node per host and gets a token for each. Anyone with it can register as that
node.

- The operator types it into a hidden prompt on that host. It goes into that host's Vault, and from there into a podman
  secret that only the node container gets. It is never in a file, a command line, a log or a commit.
- It is needed once. After that the state volume holds the node's identity, so the podman secret is removed. The volume
  is then as sensitive as the token.
- Cloudflare does not document how to revoke a token. If one leaks, the operator deletes the node. The thief still has no
  pinned host key, so the link refuses them.
- No agent sees or handles it. The prompt does not exist yet.

**What may pass.** By default every Mesh participant can reach every other, and Gateway allows what no policy matches. So
the block has to be explicit. Three layers:

1. Two Gateway network policies, in this order: allow Mesh to Mesh on TCP 48650, then block Mesh to Mesh. They cover the
   whole account, so the operator checks first that nothing else uses Mesh. They cannot name a node, only an address.
2. A firewall in the node's namespace that drops everything from the Mesh except that port. This one is ours, so it holds
   even if a policy is changed. The client may override rules in its namespace, so it is tested after enrolment.
3. On that port, the link accepts only a pinned host key.

**Still encrypted end to end.** Mesh traffic passes through Cloudflare; it is not peer to peer. Cloudflare does not say
whether it can read it. The link's own encryption settles that. Cloudflare still sees which host talks to which, when,
and how much.

**Windows and macOS.** The same two containers run inside the WSL distro or the Mac's VM, beside the enclave. The
Cloudflare client app is not used: it needs an administrator, and it would put the whole computer on the Mesh instead of
one port. The WSL kernel has what the node needs; running it there is not tested. A Mac has not been checked.

**Alternatives dropped.** A relay Worker was written and tested but not deployed (commit 4e78c0014). Cloudflare Tunnel
needs a public hostname. A LAN port was ruled out by the operator.

**For the operator**

- The `cloudflare/mesh` image runs Cloudflare's own client, and Docker Hub names no licence for it. Its terms are the
  operator's to accept.
- Mesh is in beta, on the Free plan too. No limit on nodes or traffic is documented.
- A ruling of 2026-10-03 keeps bulk data off Cloudflare. Model text is small, but it is an exception to record.

### Finding each other

Each host's landed file in `plan/fleet/peers/` gets its Mesh address next to its key. A launch with the flag on starts the
two containers, and the link dials every peer it has a key and an address for. Every step done by hand in the first run
is logged with how to automate it, and that log is the input for this part. The step that cannot be automated yet is
creating the node: today's Cloudflare sign-in has no right to do it.

### To measure before it is relied on

| Question | Why |
|---|---|
| How fast is a 16k-token answer on the 890M? | Measured on 2026-12-20 over 1,500 and 600 tokens: 17 and 16 tokens a second, so about 16 minutes. The relay policy allows 30. |
| How long until the first token of a long prompt? | Measured: 126 seconds for 26,586 tokens. The relay policy drops a stream that is silent for 120, so this limit must change or prompts must stay under about 20,000 tokens. |
| Is doris still usable meanwhile? | The GPU shares RAM with everything else on that host. |
| Does the node run in rootless podman, and get a Mesh address? | Not documented, and October's test stopped before enrolment. lenovinha tests it first. |
| Is the Mesh address the same after a restart? | Not documented. The peer file names it. |
| Does a connection stay up for 30 minutes, with minutes of silence? | No limit is documented. The link sends a keep-alive. |
| What does Mesh add to each token? | Traffic goes to Cloudflare and back. |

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
