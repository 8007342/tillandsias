S=/tmp/claude-1000/s/615438550849/scratchpad; export PATH=$S/shim:$PATH
P=/var/home/lenovinha/claudia/tillandsias/target/release/tillandsias-plan; U=http://localhost:13305/api/v1
cd /var/home/lenovinha/claudia/f9n7 || exit 1
mem(){ echo "mem $1 gpu=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader) $(free -m | awk '/Mem/{printf "ram_avail=%sMB ",$7}/Swap/{printf "swap_used=%sMB",$3}')"; }
ARGS="-b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --parallel 1${EXTRA:+ $EXTRA}"
for m in "$@"; do
  echo "##### $m"; curl -sS -X POST -H 'content-type: application/json' -d '{}' $U/unload >/dev/null; sleep 3; mem idle
  T=$(date -u +%Y-%m-%dT%H:%M:%SZ); s=$(date +%s)
  curl -sS -m 900 -H 'content-type: application/json' -d "{\"model_name\":\"$m\",\"ctx_size\":${CTX:-32768},\"llamacpp_args\":\"$ARGS\",\"save_options\":false}" $U/load | cut -c1-300; echo; echo "load_s=$(( $(date +%s)-s ))"
  podman logs --since "$T" tillandsias-dev-inference 2>&1 | grep -iE 'offloaded|model buffer|KV buffer|RS buffer|compute buffer|n_ctx  |projected|failed to fit|mtp|fit_params' | cut -c1-200 | head -24
  B=$(curl -sS $U/health | python3 -I -c 'import sys,json; print(json.load(sys.stdin)["all_models_loaded"][0]["backend_url"].rsplit("/v1",1)[0])') || { echo "LOAD FAILED"; continue; }
  pid=$(pgrep -f 'llamacpp/cuda/llama-server' | head -1); tr '\0' ' ' < /proc/$pid/cmdline | sed 's/.*--ctx-size/--ctx-size/'; echo; mem loaded
  BENCH_URL=$B BENCH_MODEL=$m BENCH_HOST=lenovinha BENCH_ENGINE="llama.cpp cuda b12973" BENCH_SERVER_PID=$pid BENCH_RUNS=3 BENCH_OUTPUT_CAP=4096 $P script run scripts/lua/bench-small-models.lua 2>&1
  python3 -I $S/ttft.py $m $B; mem after; nvidia-smi --query-gpu=power.draw,clocks.gr,temperature.gpu,utilization.gpu --format=csv,noheader
  awk '/VmRSS|RssAnon|RssFile|VmSwap/{printf "%s%dMB ",$1,$2/1024}' /proc/$pid/status; echo
done
curl -sS -X POST -H 'content-type: application/json' -d '{}' $U/unload
