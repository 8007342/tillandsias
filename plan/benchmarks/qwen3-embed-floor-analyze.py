#!/usr/bin/env python3
"""ORDER 2677-2pps. Reduce spec-refusal-calibrate TSVs to a floor table.
usage: qwen3-embed-floor-analyze.py <results.tsv>... (column `best` = top-1 cosine)"""
import csv, sys
for f in sys.argv[1:]:
    rows = list(csv.DictReader(open(f), delimiter="\t"))
    col = "best" if "best" in rows[0] else "top1"
    ins = sorted(float(r[col]) for r in rows if r["band"] == "in")
    outs = sorted(float(r[col]) for r in rows if r["band"] != "in")
    print(f"## {f}  in n={len(ins)} min={ins[0]:.4f}  out n={len(outs)} max={outs[-1]:.4f}  margin(min_in-max_out)={ins[0]-outs[-1]:+.4f}")
    for fl in (0.45, 0.50, 0.55, 0.58, 0.60, 0.62, 0.625, 0.65, 0.70, 0.75):
        print(f"  floor {fl:.3f}: false-refuse {sum(x < fl for x in ins)}/{len(ins)}  false-accept {sum(x >= fl for x in outs)}/{len(outs)}")
