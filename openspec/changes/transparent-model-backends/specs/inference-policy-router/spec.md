# inference-policy-router — delta for transparent-model-backends

## ADDED Requirements

### Requirement: BACKEND-1 — A model request goes to the backend that has the model

A forge MAY have a second OpenAI-compatible model backend. The router's
embeddings endpoint and the Local Experts endpoint resolution SHALL both send a
request to the backend that has the requested model id. With one backend
configured, requests and answers SHALL be the same as before this requirement.

#### Scenario: two backends

- **WHEN** backend A has model `a`, backend B has model `b`, and a client asks the router to embed with `b`
- **THEN** B receives the request and A receives none

#### Scenario: a lane without a router

- **WHEN** a cloud-agent lane resolves the embedder for an index whose model only B has
- **THEN** the query is sent to B

### Requirement: BACKEND-2 — Agents and users do not see backends

No model list entry, error text, tool description or menu SHALL name a backend
or say that there is more than one.

#### Scenario: the model list

- **WHEN** a client reads the router's model list with two backends up
- **THEN** no entry says which backend serves it

### Requirement: BACKEND-3 — One backend's failure leaves the other alone

A backend that is down, or that fails to load a model, SHALL NOT cause a load,
an unload or a refusal on another backend. A request for its model SHALL be
refused by name and SHALL NOT be sent to another engine under the same model id.

#### Scenario: a failed load

- **WHEN** B fails to load its model
- **THEN** A receives no load or unload request and its loaded models stay the same

### Requirement: BACKEND-4 — One index uses one embedding engine

Vectors made by different engines SHALL NOT be stored in or searched against the
same index. Changing the embedder's engine SHALL build a new index.

#### Scenario: the embedder moves to the NPU

- **WHEN** a host's embedder changes from Lemonade to OpenVINO
- **THEN** a new index is built, and the queries sent to it use the OpenVINO embedder

#### Scenario: the engine of an index is down

- **WHEN** no backend has the model that an index names
- **THEN** retrieval is lexical and no other embedder is asked

### Requirement: BACKEND-5 — Spans name the backend

A router decision span SHALL carry the name of the backend that served the turn,
and no request content.

#### Scenario: a turn on each backend

- **WHEN** one turn is served by A and one by B
- **THEN** their spans differ in `provider` and neither holds prompt or answer text

### Requirement: BACKEND-6 — The NPU embedder is used only when it retrieves as well

A host SHALL move its Local Experts embedder to the NPU only if the golden
retrieval set scores no worse there, and no chunk is cut to fit the NPU's fixed
input length.

#### Scenario: a chunk longer than the NPU input

- **WHEN** a chunk holds more tokens than the NPU model's input length
- **THEN** the index build fails with the chunk named, and the previous index stays in use

### Requirement: BACKEND-7 — A backend on another host is reached only with a pinned host key

A host SHALL serve models to another host only after both ends prove a key that a landed file in `plan/fleet/peers/`
pins, and what passes between them SHALL be encrypted so that nothing on the path can read it. Only the link's port SHALL
be reachable from the other host. The container that joins the hosts' network SHALL have no route into the enclave, and
the serving host's model server SHALL stay unpublished. With the feature off on either host, nothing SHALL listen or dial
for it.

#### Scenario: an unknown host

- **WHEN** a host whose key is in no landed peer file connects
- **THEN** the connection ends before any request byte is read

#### Scenario: another port

- **WHEN** a host on the same network connects to any other port of the joining container
- **THEN** the connection is dropped, and no address of the enclave answers

#### Scenario: the feature is off

- **WHEN** either host starts with its flag unset
- **THEN** that host opens no listener and no connection for it, and no forge gets a second chat backend

### Requirement: BACKEND-8 — The serving host's own work comes first

A peer SHALL be able to ask only for the list of models offered to it and for chat and raw completions on those models. A peer's request
SHALL NOT load, unload or reconfigure a model, and SHALL wait or be answered busy while local work needs the GPU.

#### Scenario: a model that is not listed

- **WHEN** a peer asks for a model the serving host has but does not list for it
- **THEN** the request is refused and the model server receives nothing

#### Scenario: a local user is working

- **WHEN** a peer's request arrives while a local lane is using the GPU
- **THEN** the local turn is not slowed by it, and the peer's request waits or is answered busy

#### Scenario: the caller goes away

- **WHEN** the agent cancels a turn that a peer is answering
- **THEN** the serving host's model server stops generating that answer

### Requirement: BACKEND-9 — A turn stays local unless its role is assigned to the peer

When both hosts have a role's model, the local host SHALL serve the turn unless that role is assigned to a peer. When
that peer is away or busy, the turn SHALL run locally. A link that breaks after text has reached the agent SHALL end the
turn as a retryable error, and SHALL NOT be reported as a finished answer.

#### Scenario: the peer is away

- **WHEN** a role assigned to the peer gets a turn and no peer connection is up
- **THEN** the local host serves the turn and the agent gets no error

#### Scenario: the link breaks mid-answer

- **WHEN** the link drops after part of an answer has reached the agent
- **THEN** the agent gets an error it can retry, and no second answer is joined to the first
