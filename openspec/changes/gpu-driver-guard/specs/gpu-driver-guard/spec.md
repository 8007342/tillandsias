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

### Requirement: Questions to the driver are bounded
Every `nvidia-smi` the host program runs SHALL have a time limit. While one
cannot be killed, no other SHALL be started.

#### Scenario: The driver hangs
- **WHEN** ten callers ask for free memory
- **THEN** at most one process is left waiting in the driver
