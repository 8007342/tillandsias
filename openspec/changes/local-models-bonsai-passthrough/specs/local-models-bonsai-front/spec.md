## ADDED Requirements

### Requirement: every host profile names one small front model that stays loaded

Each profile of the role map SHALL name at most one `front` model, from the
Bonsai family, with a `param_set` that fixes its context size. When the Local
Models lane starts, the host SHALL load the front before any other chat model
and SHALL keep it resident while the lane runs. No other load SHALL evict the
front. A model under a licence that is not ungated Apache-2.0 or MIT SHALL NOT
be named as a front, and the host SHALL NOT pull a front that is not on disk
without the operator's decision. (order 3065-amsg)

#### Scenario: the front is resident before the first turn

- **WHEN** the Local Models lane starts on a host whose profile names a front
  that is on disk
- **THEN** the engine lists the front as loaded, with the context size of its
  `param_set`, before the first user turn is accepted

#### Scenario: loading a large model does not unload the front

- **WHEN** the router loads the profile's largest chat model while the front
  is resident
- **THEN** the engine still lists the front as loaded

#### Scenario: a front that is not on disk is not pulled silently

- **WHEN** the profile names a front that is not on disk
- **THEN** the lane reports the front unavailable with reason `needs-download`
  and its size, and no download starts

### Requirement: the front is budgeted first and never costs the main model its place

The role map SHALL record the front's measured memory, weights and context
cache together, for each engine and device it may run on. The host SHALL
subtract that figure before computing whether any other model fits. When
loading the front would evict the main model or make it not fit, the host
SHALL NOT load the front and SHALL report `would-evict-main`. A front with no
measured memory figure SHALL NOT be loaded. (order 3065-amsg)

#### Scenario: the main model's fit accounts for the front

- **WHEN** a host has room for the main model alone but not for the main model
  and the front together
- **THEN** the main model loads, the front does not, and the lane reports the
  front unavailable with reason `would-evict-main`

#### Scenario: an unmeasured front is not loaded

- **WHEN** the profile names a front whose memory figure is absent
- **THEN** the fixture over the role map fails naming that profile

### Requirement: the front answers small talk and passes work through unchanged

Every user turn in the Local Models lane SHALL reach the front first. The
front SHALL either answer the turn itself or pass it, unchanged, to a larger
model chosen by the Local Router, local or cloud. The answer's metadata SHALL
name the model that produced it. When a turn is passed and no larger model is
available, the user SHALL be told so with the router's typed reason, and the
front SHALL NOT attempt the work itself. A candidate front SHALL be accepted
only after it passes the fixed answer-or-pass turn set kept in the repository.
(order 3065-amsg)

#### Scenario: a work turn is handed on

- **WHEN** the user asks for a code change in a lane whose front and main
  model are both loaded
- **THEN** the main model receives the user's turn byte for byte, and the
  answer's metadata names the main model

#### Scenario: a greeting stays with the front

- **WHEN** the user sends a greeting
- **THEN** the front answers, no other model receives a request, and the
  metadata names the front

#### Scenario: no larger model is available

- **WHEN** a work turn arrives while every larger model is unavailable
- **THEN** the user receives the typed reason, and no answer attempting the
  work is produced by the front

### Requirement: a host without a front behaves as it does today

When a profile names no front, or the front is unavailable for any typed
reason, the lane SHALL route turns exactly as it does without this capability,
and SHALL state once at start that no front is loaded and why. (order
3065-amsg)

#### Scenario: a floor-tier host with no room

- **WHEN** the lane starts on a host where the front is unavailable
- **THEN** a turn is routed to the same model as before this change, and the
  start line names the reason
