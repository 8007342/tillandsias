## ADDED Requirements

### Requirement: Blender takes turns on the graphics card
A `blender-python` session that is given the graphics card SHALL first take a
turn that is one for the whole computer, across all forges and shared with image
and studio jobs, and SHALL hold it until its container is gone. While it waits, its caller SHALL receive
heartbeats and its place in the queue, and SHALL be able to leave.

#### Scenario: Three renders at once
- **WHEN** a forge starts three `blender-python` sessions together
- **THEN** one runs, and the others wait and say how many are ahead

#### Scenario: Two forges
- **WHEN** a forge renders and a second forge, served by another process, starts a render
- **THEN** the second waits until the first is done

#### Scenario: A script that needs no card
- **WHEN** `TILLANDSIAS_GPU=0` is set
- **THEN** the session starts at once, without the card

#### Scenario: The caller leaves while waiting
- **WHEN** the caller closes the connection, sends a signal or types Ctrl-C
- **THEN** its place is given up and no program starts

### Requirement: A render starts only with room
Before a render starts, the host SHALL compare free graphics memory with what
the render needs, unload idle local models when it is short, and refuse the
render when it still does not fit. A model that is answering SHALL NOT be
unloaded. A host that cannot measure SHALL let the render start.

#### Scenario: Idle models hold a large card
- **WHEN** idle chat models hold 20 of 24 GB and a render needs 6
- **THEN** they are unloaded, the caller is told which, and the render starts

#### Scenario: No room
- **WHEN** the memory is still short after that
- **THEN** the session exits 75 with a `runtime_busy` reason naming both figures

### Requirement: No GPU job starts on a damaged driver
When this boot's kernel log holds the NVIDIA mapping failure, when `nvidia-smi`
cannot be killed, or when a GPU container's process survives being killed, the host SHALL
start no new GPU job, SHALL give the reason as `gpu_driver_fault`, and SHALL
show it in `gpu.status` as `driver_fault`. On the log line, the Linux tray SHALL
warn the operator on the desktop, once, to save and restart.

#### Scenario: The fault appears during a render
- **WHEN** the kernel logs the mapping failure
- **THEN** the operator is warned, and jobs that were waiting do not start

#### Scenario: A Blender session after the fault
- **WHEN** a forge runs `blender-python` without declining the card
- **THEN** no program starts, and it exits 71 with the reason and the way to run without the card

#### Scenario: Podman is only slow
- **WHEN** podman does not confirm in time that a container is gone, and its process has ended
- **THEN** no fault is recorded

### Requirement: A render without a graphics card is refused early
Status: proposed. The operator's words (2026-12-27) are "CPU only should be a
quick fail-fast instead [...] and should be an early no go"; this written form
awaits their confirmation.

A `blender-python` call that does not set `TILLANDSIAS_GPU=0` asks for the
graphics card. When it cannot have one, no program SHALL start: the call SHALL
exit 72 with a `gpu_required` or `gpu-required` reason and the way to run
without the card. A forge whose client cannot decline the card SHALL keep its
former behaviour: a session without the card, and a notice when one was present.

#### Scenario: Podman cannot attach the card
- **WHEN** podman refuses the NVIDIA device
- **THEN** the call exits 72 and names podman's reason

#### Scenario: A computer without a usable card
- **WHEN** the host has no NVIDIA CDI device, no WSL2 one and no render node Blender can use
- **THEN** the call exits 72 without waiting for a turn, and says whether there is no card, no CDI file, or no permission

#### Scenario: The host does not run the script
- **WHEN** the host lane is absent or refuses, and the forge has a cached bpy environment
- **THEN** the call exits 72, and that environment is not used

#### Scenario: A script that needs no card, without a host lane
- **WHEN** `TILLANDSIAS_GPU=0` is set and the forge has a cached bpy environment
- **THEN** the script runs there

#### Scenario: An older forge
- **WHEN** the client does not say whether it wants the card, and podman refuses it
- **THEN** the session runs without the card and says so

### Requirement: An AMD or Intel card on Linux reaches Blender
Where neither WSL2 nor NVIDIA through CDI gives Blender a card, the host SHALL
pass one render node that its user can open, a discrete card before an
integrated one, and SHALL tell the caller which card is used. It SHALL first run
Blender once with that node and SHALL NOT start the session on it when Blender
would still draw in software. It SHALL NOT change permissions on the host.

#### Scenario: Two cards
- **WHEN** a host has an integrated and a discrete AMD card
- **THEN** the session gets the discrete card's node only, and the caller sees its name

#### Scenario: The NVIDIA card does not attach
- **WHEN** podman refuses the NVIDIA device and the host has another card
- **THEN** the session uses that one, and the caller is told why

#### Scenario: The node attaches but Blender would draw in software
- **WHEN** no node gives Blender a real driver
- **THEN** the call exits 72 and names each node with its reason

#### Scenario: A card that shares system memory
- **WHEN** such a card's memory and the free RAM, less a reserve for the desktop, are short
- **THEN** idle local models are unloaded, and the call exits 75 when that is not enough

### Requirement: Questions to the driver are bounded
Every `nvidia-smi` the host program runs SHALL have a time limit. While one
cannot be killed, no other SHALL be started.

#### Scenario: The driver hangs
- **WHEN** ten callers ask for free memory
- **THEN** at most one process is left waiting in the driver
