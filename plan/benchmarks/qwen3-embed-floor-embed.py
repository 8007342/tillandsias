#!/usr/bin/env python3
"""ORDER 2677-2pps. Embed a chunks.jsonl (from `tillandsias-plan spec-index`)
through an OpenAI-shape /v1/embeddings endpoint, writing an index dir that
`tillandsias-plan spec-refusal-calibrate --index-dir` reads.

usage: qwen3-embed-floor-embed.py <chunks.jsonl> <out-dir> <base-url> <model> [kinds,comma] [doc-prefix]
(doc-prefix e.g. "search_document: " for nomic; written to .prefix)
Documents are embedded bare (Qwen3-Embedding takes no document prefix), cut at
6000 chars like scripts/spec-index-ensure.sh. Resumable: appends to vectors.
"""
import json, os, sys, time, urllib.request

src, out, base, model = sys.argv[1:5]
kinds = set(sys.argv[5].split(",")) if len(sys.argv) > 5 and sys.argv[5] else None
prefix = sys.argv[6] if len(sys.argv) > 6 else ""
os.makedirs(out, exist_ok=True)
chunks = [json.loads(l) for l in open(src)]
if kinds:
    chunks = [c for c in chunks if c["kind"] in kinds]
with open(os.path.join(out, "chunks.jsonl"), "w") as f:
    for c in chunks:
        f.write(json.dumps(c) + "\n")
open(os.path.join(out, ".model"), "w").write(model + "\n")
if prefix:
    open(os.path.join(out, ".prefix"), "w").write(prefix.strip() + "\n")
vp = os.path.join(out, "vectors.jsonl")
done = sum(1 for _ in open(vp)) if os.path.exists(vp) else 0
B = int(os.environ.get("BATCH", "16"))
t0 = time.time()
with open(vp, "a") as vf:
    for i in range(done, len(chunks), B):
        batch = [prefix + (c["text"][:6000] or " ") for c in chunks[i:i + B]]
        req = urllib.request.Request(base.rstrip("/") + "/embeddings",
            data=json.dumps({"model": model, "input": batch}).encode(),
            headers={"Content-Type": "application/json"})
        data = json.load(urllib.request.urlopen(req, timeout=1800))["data"]
        for d in sorted(data, key=lambda d: d["index"]):
            vf.write(json.dumps([round(x, 6) for x in d["embedding"]]) + "\n")
        vf.flush()
        n = i + len(batch)
        if (n // B) % 20 == 0 or n == len(chunks):
            r = (n - done) / (time.time() - t0)
            print(f"{n}/{len(chunks)} {r:.1f} chunks/s eta {(len(chunks)-n)/r/60:.0f} min", flush=True)
