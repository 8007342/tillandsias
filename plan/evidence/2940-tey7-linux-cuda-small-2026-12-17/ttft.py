import sys,json,random,subprocess
model,url=sys.argv[1:3]
W="the cache stores a value under key and evicts oldest entry when full while reader waits lock thread queue parser token index file path error retry".split()
def go(n,seed,mt=64):
    r=random.Random(seed); t=" ".join(r.choice(W) for _ in range(n))
    b=json.dumps({"model":model,"messages":[{"role":"user","content":t+"\nSummarise the text above."}],"max_tokens":mt,"temperature":0,"cache_prompt":False})
    p=subprocess.run(["curl","-sS","-m","600",url+"/v1/chat/completions","-H","content-type: application/json","-d","@-"],input=b,capture_output=True,text=True)
    return json.loads(p.stdout)["timings"]
short=[go(1900,i) for i in range(10)]
v=sorted(x["prompt_ms"] for x in short)
print(json.dumps({"model":model,"short_prompt_tokens":short[0]["prompt_n"],"ttft_ms_p50":round(v[4]),"ttft_ms_p90":round(v[8]),"decode_tps_median":round(sorted(x["predicted_per_second"] for x in short)[4],1)}))
for i in range(2):
    l=go(20000,100+i,128); print(json.dumps({"model":model,"long_prompt_tokens":l["prompt_n"],"ttft_ms":round(l["prompt_ms"]),"prefill_tps":round(l["prompt_per_second"]),"decode_tps":round(l["predicted_per_second"],1)}))
