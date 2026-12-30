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
