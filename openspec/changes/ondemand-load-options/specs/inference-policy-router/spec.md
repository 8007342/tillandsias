# inference-policy-router — delta for ondemand-load-options

## ADDED Requirements

### Requirement: FORGE-ROUTER-6b — On-demand loads start from saved options that fit

Ruling b covers resident models. Beyond it, on the gpu-cuda tier the
inference lane SHALL save options at preload, once, with no timer, for every
downloaded chat model that is not on the resident list. These rules apply:

- Only missing fields SHALL be filled. A `ctx_size` or `llamacpp_args` that
  is already saved SHALL be left as it is, and no value SHALL be lowered.
- A missing `ctx_size` SHALL be at least 32768.
- `-ngl 99` SHALL be saved only when the model's need fits the free VRAM
  measured at that moment, with headroom (at least 1024 MiB, or a tenth of
  the free VRAM). The need is computed by the lane's one fit rule,
  `_tll_need_mib`.
- When the model's size or the free VRAM is unknown, no `-ngl` SHALL be
  saved.

Resident models keep their param_sets. The step SHALL run by default (the operator's decision, 2026-12-20)
and SHALL be off when `TILLANDSIAS_LANE_ONDEMAND_OPTIONS` is `0`, `off` or
`false`.

#### Scenario: a 14B on a card with room

- **WHEN** Qwen3-14B-GGUF (7.96 GB) is downloaded but not resident, and the free VRAM is ample
- **THEN** its saved options are ctx 32768 and `-b 2048 -ub 2048 -ngl 99`

#### Scenario: the same model on a tight card

- **WHEN** 6 GB of VRAM is free
- **THEN** its saved options are ctx 32768 and no `llamacpp_args`

#### Scenario: someone else's options

- **WHEN** a model already has a saved ctx and saved args
- **THEN** the lane sends no request for it
