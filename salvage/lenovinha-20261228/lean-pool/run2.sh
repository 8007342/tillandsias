#!/bin/bash
# Loads one model, measures it alone, then runs the ten samples.
set -u
W=/var/home/lenovinha/lean-pool; U=http://localhost:13305/api/v1
C="podman exec -i tillandsias-dev-inference curl -sS -m 300 -H content-type:application/json"
IMG=localhost/lenovinha-lean-pool:4.37.1
A=26d9b95:lean/LeanBoard/Proofs/Erdos1084EasyUpperD2; B=50481b1:lean/LeanBoard/Proofs/Erdos889V0Gt1
L="$A/SectorInner.lean $A/DistOfInner.lean $A/CountByOrientation.lean $A/ExistsTop.lean $A/FLe.lean $B/Bridge.lean $B/Split.lean $B/EvenExponent.lean $B/NeThreePow.lean $B/OtherPrime.lean"
printf '127.0.0.1 localhost inference\n' > $W/hosts
git -C $W/repo show $A/SectorInner.lean > $W/repo/prompt.txt || exit 1
cp $W/par.py $W/repo/par.py
box(){ podman run --rm --cap-drop=ALL --security-opt=no-new-privileges --userns=keep-id:uid=1000,gid=1000 --network container:tillandsias-dev-inference -v $W/hosts:/etc/hosts:ro,Z -v $W/repo:/work:Z -w /work -e ROUNDS=2 -e SAMPLES=2 -e MAX_TOKENS=4000 $IMG "$@"; }
one(){ # model ctx args levels
  $C -d '{}' $U/unload > /dev/null
  $C -d "{\"model_name\":\"$1\",\"ctx_size\":$2,\"llamacpp_args\":\"$3\",\"save_options\":false}" $U/load | grep -q '"success"' || { echo "LOAD FAILED $1"; return 1; }
  echo "=== $1 $(date -u +%FT%TZ) gpu=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader)"
  box python3 par.py "$1" prompt.txt "$4" || return 1
  box lua scripts/local_prover.lua "$1" http://inference:13305/api/v1 /work/results-lenovinha.jsonl $L
  echo "prover_rc=$?"
}
Q="-ngl 99 -b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --kv-unified"
L2=/home/ollama/.ollama/models/.tools/lemonade/2026.50.5/lemonade
# HOLD (lean-forge, 2026-12-20): checks only, no counted lemmas until local_prover.lua uses scripts/prompts.lua.
check(){ # name repo file sha256 ctx args levels
  local M=user.$1 H F GOT
  echo "=== $M pull start $(date -u +%FT%TZ)"
  podman exec tillandsias-dev-inference $L2 --host localhost --port 13305 pull $M --checkpoint main "$2:$3" --recipe llamacpp --label reasoning > $W/pull-$1.log 2>&1 || { echo "PULL FAILED"; tail -c 300 $W/pull-$1.log; return 1; }
  echo "pull end $(date -u +%FT%TZ)"
  H=/home/ollama/.ollama/models/.lemonade/hf/hub/models--${2/\//--}/snapshots
  F=$(podman exec tillandsias-dev-inference find $H -name "$3")
  GOT=$(podman exec tillandsias-dev-inference sha256sum "$F" | cut -d' ' -f1)
  [ "$GOT" = "$4" ] || { echo "SHA MISMATCH got=$GOT; not loaded"; return 1; }
  echo "sha256 ok $F"
  echo "chat_template keys in header: $(podman exec tillandsias-dev-inference head -c 20000000 "$F" | grep -a -o 'tokenizer.chat_template' | wc -l)"
  $C -d '{}' $U/unload > /dev/null
  $C -d "{\"model_name\":\"$M\",\"ctx_size\":$5,\"llamacpp_args\":\"$6\",\"save_options\":false}" $U/load | grep -q '"success"' || { echo "LOAD FAILED"; return 1; }
  echo "loaded ctx=$5 gpu=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader)"
  box python3 par.py $M prompt.txt "$7"
}
Q="-ngl 99 -b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0"
check Pythagoras-Prover-4B-GGUF tinyopsec/Pythagoras-Prover-4B-GGUF model_q4_k_m.gguf 2e2ef65b9c91528ed60cd629c03e70217b5c9c41785b7e3c17f2693866a16023 8192 "$Q --parallel 1 --cache-ram 1024" 1
check Kimina-Prover-Distill-1.7B-GGUF mradermacher/Kimina-Prover-Distill-1.7B-GGUF Kimina-Prover-Distill-1.7B.Q4_K_M.gguf 4f0b629850d8168e6c3c1ce2cb604a515db4bc5d35d8399c06f91797825b0802 40960 "$Q --parallel 4 --kv-unified --cache-ram 1024" 1,2,4
echo "finished; prover runs on hold"
