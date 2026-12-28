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
one Qwen3.5-4B-MTP-GGUF 131072 "$Q --no-mmproj-offload --reasoning-budget 0 --parallel 4" 1,2,4
one user.Goedel-Prover-V2-8B-GGUF 32768 "$Q --parallel 2" 1,2
echo finished
