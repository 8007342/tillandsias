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
box(){ podman run --rm --cap-drop=ALL --security-opt=no-new-privileges --userns=keep-id:uid=1000,gid=1000 --network container:tillandsias-dev-inference -v $W/hosts:/etc/hosts:ro,Z -v $W/repo:/work:Z -w /work -e ROUNDS=2 -e SAMPLES=2 -e MAX_TOKENS=${MT:-4000} $IMG "$@"; }
one(){ # model ctx args levels
  $C -d '{}' $U/unload > /dev/null
  $C -d "{\"model_name\":\"$1\",\"ctx_size\":$2,\"llamacpp_args\":\"$3\",\"save_options\":false}" $U/load | grep -q '"success"' || { echo "LOAD FAILED $1"; return 1; }
  echo "=== $1 $(date -u +%FT%TZ) gpu=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader)"
  box python3 par.py "$1" prompt.txt "$4" || return 1
  box lua scripts/local_prover.lua "$1" http://inference:13305/api/v1 /work/results-clean.jsonl $L
  echo "prover_rc=$?"
}
Q="-ngl 99 -b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --kv-unified"
mem(){ echo "mem $1 $(free -m | awk '/Mem/{a=$7}/Swap/{s=$3}END{print "avail_mb="a" swap_used_mb="s}')"; }
git -C $W/repo checkout -q --detach 37d494f || exit 1
echo "script $(git -C $W/repo rev-parse --short HEAD)"
Q="-ngl 99 -b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --cache-ram 1024"
# Control, with the largest model resident: the finished proofs must be accepted, an untouched sorry must not be.
$C -d '{}' $U/unload > /dev/null
$C -d "{\"model_name\":\"user.Goedel-Prover-V2-8B-GGUF\",\"ctx_size\":32768,\"llamacpp_args\":\"$Q --kv-unified --parallel 2\",\"save_options\":false}" $U/load | grep -q '"success"' || { echo "LOAD FAILED control"; exit 1; }
mem before-control
mkdir -p $W/repo/lean/.lake/tmp-local
good=0; n=0
for e in $L; do
  p=${e#*:}; ns=$(git -C $W/repo show origin/main:$p | sed -n 's/^namespace \(.*\)/\1/p' | head -1); d=$(git -C $W/repo show $e | sed -n 's/^theorem \([^ ({:[]*\).*/\1/p' | tail -1)
  { git -C $W/repo show origin/main:$p; printf '\n#print axioms %s.%s\n' "$ns" "$d"; } > $W/repo/lean/.lake/tmp-local/control.lean
  t=$(date +%s); out=$(podman run --rm --cap-drop=ALL --security-opt=no-new-privileges --userns=keep-id:uid=1000,gid=1000 --network none -v $W/repo:/work:Z -w /work/lean $IMG lake env timeout -k 5 180 lean .lake/tmp-local/control.lean 2>&1); rc=$?
  n=$((n+1)); v=BAD
  if [ $rc = 0 ] && ! grep -q 'sorryAx\|: error' <<< "$out" && grep -q 'axioms' <<< "$out"; then v=accepted; good=$((good+1)); fi
  echo "control $(basename $p) $v rc=$rc $(( $(date +%s) - t ))s $( [ $v = BAD ] && grep -m1 error <<< "$out" | cut -c1-160)"
done
rm -f $W/repo/lean/.lake/tmp-local/control.lean
echo "control_accepted=$good/$n"
[ $good -gt 0 ] || { echo "CONTROL FAILED: no known proof accepted; stopping"; exit 1; }
mem after-control
one Qwen3.5-4B-MTP-GGUF 131072 "$Q --kv-unified --no-mmproj-offload --reasoning-budget 0 --parallel 4" 1; mem after-qwen
one user.Kimina-Prover-Distill-1.7B-GGUF 40960 "$Q --kv-unified --parallel 4" 1; mem after-kimina
one user.Pythagoras-Prover-4B-GGUF 8192 "$Q --parallel 1" 1; mem after-pythagoras
export MT=8000
echo "Goedel again with MAX_TOKENS=8000: about half of its replies at 4000 were cut off"
one user.Goedel-Prover-V2-8B-GGUF 32768 "$Q --kv-unified --parallel 2" 1; mem after-goedel
echo finished
