# inference-policy-router delta

@trace order:2778-66qw, order:2778-zczq, order:2778-dy4p, order:2773-wubi

## ADDED Requirements

### Requirement: FORGE-ROUTER-7 — One Local Router serves the main lane and Local Experts
The in-forge Local Router SHALL start in every forge, whatever the agent
harness, and SHALL be the one endpoint through which both the main lane's local
models and Local Experts' chat calls are served. The main lane's model SHALL be
admitted first. An Experts call SHALL NOT wait in the main lane's busy back-off,
SHALL NOT cause a load that evicts the main lane's model, and SHALL fall to the
excerpts stage at once when no Experts rung is resident or fits beside the main
model. The router SHALL emit its decision span with `lane=expert` for Experts
calls.

#### Scenario: a non-OpenCode forge has the router
- **WHEN** a Claude Code forge starts
- **THEN** the Local Router answers on its named endpoint, as it does in an OpenCode forge

#### Scenario: Experts never evict the main model
- **WHEN** the main lane's coder is resident, memory admits no Experts rung beside it, and an Experts question arrives
- **THEN** the coder stays resident, no load is requested, and the answer is the cited excerpts with `skipped` naming `would-evict-main`

#### Scenario: Experts do not queue behind a busy main model
- **WHEN** the main model is answering busy and an Experts question arrives with a resident small explainer
- **THEN** the Experts answer is served without a 2-16 s wait

### Requirement: FORGE-ROUTER-8 — The host-side Local Router owns pull and load; downloads are the operator's decision
Pulls and loads SHALL be performed only by the host-side half of the Local
Router; the in-forge router SHALL keep no load path (FORGE-ROUTER-6) and SHALL
ask the host side. A model absent from disk SHALL make its rung unavailable with
reason `needs-download` and the download size, and SHALL be pulled only after
the operator's decision. No model SHALL be pulled under a licence that is not
ungated and permissive, or not accepted through `accept-licence`.

#### Scenario: a missing explainer
- **WHEN** the best-fitting explainer for the host is not on disk
- **THEN** the rung is reported unavailable as `needs-download` with its size, the next rung down answers, and nothing is downloaded

#### Scenario: a gated model is never a candidate
- **WHEN** the candidate list is built
- **THEN** no model under a gated, community or research licence appears in it
