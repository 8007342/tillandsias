## ADDED Requirements

### Requirement: Lemonade Server runs beside ollama on the enclave only

The inference container SHALL run Lemonade Server beside ollama and expose its OpenAI-compatible API to enclave peers at `http://inference:13305/api/v1`. The container SHALL NOT publish port 13305, or any other port, to the host. The host SHALL reach Lemonade only over a socket channel, such as `podman exec` into the container. The Lemonade release SHALL be pinned by the sha256 its publisher records for the release asset. Lemonade SHALL keep its state (backends, configuration, weights) in the model volume. A Lemonade lane that cannot start SHALL NOT stop ollama, and `TILLANDSIAS_LEMONADE=0` SHALL leave the lane off.

#### Scenario: a forge reaches Lemonade by name

- **WHEN** a forge on the enclave requests `GET http://inference:13305/api/v1/models`
- **THEN** Lemonade answers 200 with its model list

#### Scenario: nothing is published to the host

- **WHEN** the inference container is running
- **THEN** `podman port` lists no mapping for it, and nothing on the host listens on 13305 on its behalf

#### Scenario: a missing Lemonade binary does not take ollama down

- **WHEN** the Lemonade binary is absent or its state directory cannot be created
- **THEN** the entrypoint logs one line naming the cause, and `inference:11434` keeps serving

### Requirement: Forges are pointed at the enclave Lemonade unless a host relay is live

The launcher SHALL set `TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1` on every forge it starts while no tray has dialed or announced the host Lemonade relay. While a relay is live, the launcher SHALL leave the variable unset, so the forge keeps its relay default. Every default address in this lane SHALL be a hostname, never a literal loopback IP.

#### Scenario: Linux forge

- **WHEN** a forge is launched on a Linux host, where no tray dials the relay
- **THEN** its environment carries `TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1`

#### Scenario: Windows forge with the relay armed

- **WHEN** the Windows tray has dialed the relay before the launch
- **THEN** the forge's environment does not carry `TILLANDSIAS_LEMONADE_URL` from the launcher

### Requirement: Model switching on a shared GPU is rate-limited

Lemonade on a GPU that also drives the host display SHALL NOT cycle model loads and evictions on that GPU without limit. Within one container, it SHALL NOT alternate between two GPU runtimes (ROCm and Vulkan).

#### Scenario: two clients contend for one embedding slot

- **WHEN** two clients alternately request two different embedding models on the shared iGPU
- **THEN** loads are serialised and rate-limited, and the host display stays responsive
