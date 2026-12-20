#!/bin/bash
# emb.sh <label> <runs>: time embeddings of the four experts-probe prompts; print seconds per request
U=http://127.0.0.1:13399/api/v1
for r in $(seq "$2"); do for p in "Name the capital of France in one word." "Count from one to five, separated by commas." "fn add(a: i32, b: i32) -> i32 { a + b }" "A device is trusted only after its output agrees with the CPU."; do
  jq -nc --arg p "$p" '{model:"Qwen3-Embedding-0.6B-GGUF",input:$p}' | curl -sS -m 60 $U/embeddings -H 'content-type: application/json' -d @- -o /dev/null -w '%{time_total}\n'
done; done > /var/home/tlatoani/claudia/npu-lab/emb-$1.txt
sort -n /var/home/tlatoani/claudia/npu-lab/emb-$1.txt | awk -v l="$1" '{a[NR]=$1} END{printf "%s n=%d p50=%.3f p90=%.3f max=%.3f\n", l, NR, a[int(NR*0.5+0.5)], a[int(NR*0.9+0.5)], a[NR]}'
