#!/usr/bin/env bash
# ORDER 2677-2pps. Throwaway CPU-only llama-server for the Qwen3-Embedding-4B
# refusal-floor benchmark. No /dev/dri is passed and the vulkan backend dir is
# not mounted, so the 780M is never touched; no Lemonade is contacted.
# Usage: qwen3-embed-floor-server.sh <model.gguf> [port]   (stop: podman stop floor-embed)
set -euo pipefail
model="$1"; port="${2:-18731}"
tools="${TILLANDSIAS_LLAMA_TOOLS:-$HOME/.cache/tillandsias/models/.tools/lib/ollama}"
exec podman run --rm --name floor-embed --memory 12g --cpus 14 \
  -p "127.0.0.1:${port}:8080" \
  -v "$tools:/llama:ro,z" -v "$model:/model.gguf:ro,z" \
  -e LD_LIBRARY_PATH=/llama -e GGML_BACKEND_DIR=/llama \
  --entrypoint /llama/llama-server localhost/tillandsias-inference:latest \
  -m /model.gguf --embedding --pooling "${POOLING:-last}" -c "${CTX:-8192}" -b "${CTX:-8192}" -ub "${CTX:-8192}" \
  -np 1 -t 14 --host 0.0.0.0 --port 8080
