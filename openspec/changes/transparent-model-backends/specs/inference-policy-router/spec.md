# inference-policy-router — delta for transparent-model-backends

## ADDED Requirements

### Requirement: BACKEND-1 — A model request goes to the backend that lists the model

The forge SHALL hold a list of OpenAI-compatible model backends. The router and
the Local Experts endpoint resolution SHALL both send a request to the backend
that lists the requested model id. The router's model list SHALL be the union of
the backends' lists. With one backend configured, behaviour SHALL be the same as
before this requirement.

#### Scenario: two backends

- **WHEN** backend A lists model `a`, backend B lists model `b`, and a client asks the router for `b`
- **THEN** B receives the request and A receives none
- **AND** the router's model list holds both `a` and `b`

#### Scenario: a lane without a router

- **WHEN** a cloud-agent lane resolves the embedder for an index whose model only B lists
- **THEN** the query is sent to B

### Requirement: BACKEND-2 — Agents and users do not see backends

No model list entry, error text, tool description or menu SHALL name a backend
or say that there is more than one.

#### Scenario: the model list

- **WHEN** a client reads the router's model list with two backends up
- **THEN** no entry says which backend serves it

### Requirement: BACKEND-3 — One backend's failure leaves the other alone

A backend that is down, or that fails to load a model, SHALL NOT cause a load,
an unload or a refusal on another backend. Its models SHALL leave the list until
it answers again. A request SHALL NOT be sent to another engine under the same
model id.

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

- **WHEN** no backend lists the model that an index names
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
