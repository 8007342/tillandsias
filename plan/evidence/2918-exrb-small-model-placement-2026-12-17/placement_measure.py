"""Measure small resident models per device: p50/p90 latency and agreement with the CPU.

Agreement follows crates/tillandsias-core/src/experts_probe.rs (PROMPT_SET_ID experts-probe-v1):
chat = exact match of the first 16 greedy tokens at temperature 0 (compared as text of a
16-token completion), embeddings = cosine >= 0.99 against the CPU vector.
Usage: python -I placement_measure.py <out.json> <runs>
"""
import json, math, sys, time, urllib.request

BASE = "http://localhost:13305/api/v1"
PROMPTS = [
    "Name the capital of France in one word.",
    "Count from one to five, separated by commas.",
    "fn add(a: i32, b: i32) -> i32 { a + b }",
    "A device is trusted only after its output agrees with the CPU.",
]
COSINE_MIN = 0.99

def call(path, body, timeout=900):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())

def unload_all():
    try: call("/unload", {})
    except Exception as e: print("unload:", e)

def load(model, backend=None):
    unload_all()
    body = {"model_name": model}
    if backend: body["llamacpp_backend"] = backend
    t = time.time(); call("/load", body); return round(time.time() - t, 2)

def pct(xs, p):
    xs = sorted(xs); k = (len(xs) - 1) * p; f = math.floor(k); c = math.ceil(k)
    return xs[f] if f == c else xs[f] + (xs[c] - xs[f]) * (k - f)

def chat_run(model, runs):
    lat, outs = [], []
    for _ in range(runs):
        o = []
        for p in PROMPTS:
            t = time.time()
            r = call("/chat/completions", {"model": model, "messages": [{"role": "user", "content": p}],
                                           "max_tokens": 16, "temperature": 0, "stream": False})
            lat.append(time.time() - t)
            o.append(r["choices"][0]["message"].get("content") or "")
        outs.append(o)
    return lat, outs

def embed_run(model, runs):
    lat, vecs = [], []
    for _ in range(runs):
        v = []
        for p in PROMPTS:
            t = time.time()
            r = call("/embeddings", {"model": model, "input": p})
            lat.append(time.time() - t)
            v.append(r["data"][0]["embedding"])
        vecs.append(v)
    return lat, vecs

def cos(a, b):
    if len(a) != len(b): return -1.0
    d = sum(x * y for x, y in zip(a, b)); na = math.sqrt(sum(x * x for x in a)); nb = math.sqrt(sum(y * y for y in b))
    return d / (na * nb) if na and nb else -1.0

def main():
    out_path, runs = sys.argv[1], int(sys.argv[2])
    res = {"prompt_set": "experts-probe-v1", "runs": runs, "lemonade": call("/health", {}) if False else None, "rows": []}
    try:
        with urllib.request.urlopen(BASE + "/health", timeout=10) as r: res["lemonade"] = json.loads(r.read()).get("version")
    except Exception as e: res["lemonade"] = str(e)
    chat = [("Qwen3-4B-Instruct-2507-GGUF", "cpu", "cpu"), ("Qwen3-4B-Instruct-2507-GGUF", "vulkan", "gpu"),
            ("Qwen3-4B-Instruct-2507-NPU", None, "npu")]
    emb = [("Qwen3-Embedding-0.6B-GGUF", "cpu", "cpu"), ("Qwen3-Embedding-0.6B-GGUF", "vulkan", "gpu")]
    ref = None
    for model, backend, dev in chat:
        row = {"class": "classifier", "model": model, "device": dev, "backend": backend or "ryzenai-llm"}
        try:
            row["load_s"] = load(model, backend)
            lat, outs = chat_run(model, runs)
            row.update(p50_s=round(pct(lat, .5), 3), p90_s=round(pct(lat, .9), 3), n=len(lat))
            stable = all(o == outs[0] for o in outs)
            if dev == "cpu": ref = outs[0]
            row["self_stable"] = stable
            row["agrees_with_cpu"] = (ref is not None and all(o == ref for o in outs))
            row["sample"] = outs[0]
        except Exception as e:
            row["error"] = str(e)[:300]
        print(json.dumps(row)); res["rows"].append(row)
    eref = None
    for model, backend, dev in emb:
        row = {"class": "embedder", "model": model, "device": dev, "backend": backend}
        try:
            row["load_s"] = load(model, backend)
            lat, vecs = embed_run(model, runs)
            row.update(p50_s=round(pct(lat, .5), 4), p90_s=round(pct(lat, .9), 4), n=len(lat))
            if dev == "cpu": eref = vecs[0]
            mins = [min(cos(a, b) for a, b in zip(v, eref)) for v in vecs] if eref else []
            row["min_cosine_vs_cpu"] = round(min(mins), 6) if mins else None
            row["agrees_with_cpu"] = bool(mins) and min(mins) >= COSINE_MIN
        except Exception as e:
            row["error"] = str(e)[:300]
        print(json.dumps(row)); res["rows"].append(row)
    unload_all()
    json.dump(res, open(out_path, "w"), indent=1)

main()
