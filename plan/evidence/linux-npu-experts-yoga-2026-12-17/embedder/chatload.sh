#!/bin/bash
# chatload.sh <seconds>: keep the NPU model answering experts-sized prompts
end=$((SECONDS+$1)); n=0
ctx=$(head -c 3500 /var/home/tlatoani/claudia/tillandsias/openspec/specs/enclave-network/spec.md | jq -Rs .)
while [ $SECONDS -lt $end ]; do
  curl -sS -m 60 http://127.0.0.1:13399/api/v1/chat/completions -H 'content-type: application/json' -d "{\"model\":\"qwen3.5-2b-FLM\",\"messages\":[{\"role\":\"system\",\"content\":$ctx},{\"role\":\"user\",\"content\":\"Summarise the network rule in one sentence.\"}],\"max_tokens\":60,\"think\":false}" -o /dev/null; n=$((n+1))
done; echo "chat requests during load: $n"
