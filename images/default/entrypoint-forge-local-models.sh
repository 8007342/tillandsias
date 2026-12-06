#!/usr/bin/env bash
# entrypoint-forge-local-models.sh — the tray's "Local Models" lane (order 2573-lmlb).
# @trace order:2573-lmlb, spec:default-image
#
# OpenCode on the host's Lemonade models only: the OpenCode entrypoint, run
# with TILLANDSIAS_OPENCODE_LANE=local-models, which picks the Lemonade URL
# (relay on Windows, inference:13305 on Linux), makes "Router LemonadeLocal"
# the default agent and launches with --auto (auto-approve, as the other
# harnesses run). No cloud credential reaches this forge.
export TILLANDSIAS_OPENCODE_LANE=local-models
exec /usr/local/bin/entrypoint-forge-opencode.sh "$@"
