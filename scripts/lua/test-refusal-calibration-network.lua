#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59
-- @env PATH HOME TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_BIN
-- inputs: scripts/lua/measure-bands.lua scripts/lua/measure-recall-at-k.lua scripts/lua/inject-negatives.lua lib/lua/common/embed_http.lua lib/lua/common/
--
-- test-refusal-calibration-network.lua — hermetic fixture for the three
-- refusal-calibration tools that talk to an inference endpoint (Lua ports of
-- measure-bands.sh, measure-recall-at-k.sh, inject-negatives.sh). A stub curl
-- and a stub plan binary in a scratch dir stand in for the endpoint and for
-- spec-retrieve; nothing leaves the host.
--
--   B1 BANDS     rows carry top1/top2/margin from the retrieve; an embed
--                failure and an empty embedding are NOT scored
--   B2 BANDS     missing --model refuses; a plan binary without spec-retrieve
--                is could-not-run by name
--   B3 MUTANT    a margin computed top2-top1 fails B1
--   B4 LOCALE    under a comma LC_ALL the margin still prints a dot (took over
--                1254-fdsu's measure-bands arm from test-awk-float-lc-numeric.sh)
--   R1 RECALL    SUPPORTED stops at its rank; CONTRADICTION and JUDGE-EMPTY
--                walk every rank
--   R2 RECALL    --hybrid passes the question text to spec-retrieve
--   R3 MUTANT    a walk that does not stop at SUPPORTED fails R1
--   I1 INJECT    negatives append in jq field order with the server's raw
--                vector, and the join is proven
--   I2 INJECT    a misaligned source is blocked before anything is copied
--   I3 MUTANT    an append that mis-joins vectors is caught by the join proof
--
-- Verdict: ok:refusal-calibration-network-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("refusal-calibration-network-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end

local W = T:scratch("stub")
fs.mkdir(W.rel .. "/bin"); fs.mkdir(W.rel .. "/idx")
fs.write(W.rel .. "/bin/curl", table.concat({
    "#!/bin/sh",
    'url=""; body=""; fail=0; out=""',
    'while [ $# -gt 0 ]; do case "$1" in -d) body="$2"; shift 2;; --fail-with-body) fail=1; shift;;',
    '  -o) out="$2"; shift 2;; --max-time|-H|-X) shift 2;; http*) url="$1"; shift;; *) shift;; esac; done',
    '[ -n "$out" ] && exec >"$out"',
    'case "$url" in',
    '*/v1/embeddings)',
    '  case "$body" in *FAILME*) [ "$fail" = 1 ] && { echo "{}"; exit 22; };; esac',
    '  case "$body" in *EMPTYME*) echo \'{"data":[]}\'; exit 0;; esac',
    '  n=$(printf "%s" "$body" | wc -c | tr -d " ")',
    '  printf \'{"data":[{"embedding":[0.%s1234567890123457, -1.5e-05, %s]}]}\\n\' "$n" "$n";;',
    '*/api/ps) echo \'{"models":[{"name":"m1"}]}\';;',
    '*/api/generate) case "$body" in',
    '  *keep_alive*) echo "{}";; *CONTRA*) echo \'{"response":" yes."}\';; *SILENT*) echo \'{"response":"  "}\';;',
    '  *"MISSING the information"*) case "$body" in *ANSWERS*) echo \'{"response":"No"}\';; *) echo \'{"response":"YES"}\';; esac;;',
    '  *) case "$body" in *ANSWERS*) echo \'{"response":"yes"}\';; *) echo \'{"response":"no"}\';; esac;; esac;;',
    '*) exit 7;;',
    'esac',
}, "\n") .. "\n")
local function plan_stub(name, caps)
    fs.write(W.rel .. "/bin/" .. name, table.concat({
        "#!/bin/sh",
        'case "$1" in capabilities) printf "' .. caps .. '";;',
        'spec-retrieve) qv=""; h=a; while [ $# -gt 0 ]; do [ "$1" = --query-vec ] && qv="$2"; [ "$1" = --query-text ] && h=h; shift; done',
        '  n=$(cut -c1-6 "$qv" | tr -cd "0-9" | cut -c1-3)',
        '  printf \'[\\n {"path": "%s/%s.md", "kind": "spec", "score": 0.%s, "text": "first ANSWERS hit"},\\n {"path": "b/%s.md", "kind": "code", "score": 0.0%s, "text": "second hit"}\\n]\\n\' "$h" "$n" "$n" "$n" "$n";;',
        'esac',
    }, "\n") .. "\n")
    proc.run{ argv = { "chmod", "+x", W.abs .. "/bin/" .. name } }
end
proc.run{ argv = { "chmod", "+x", W.abs .. "/bin/curl" } }
plan_stub("plan", "spec-retrieve\\n")
plan_stub("oldplan", "spec-index\\n")

local function run(tool, args, extra)
    local argv = { PLAN, "script", "run", tool, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local e = { PATH = W.abs .. "/bin:" .. (env.get("PATH") or ""), TILLANDSIAS_PLAN_BIN = W.abs .. "/bin/plan",
        TILLANDSIAS_INFERENCE_ENDPOINT = "http://stub", TILLANDSIAS_RECALL_UNLOAD_SETTLE_S = "0" }
    for k, v in pairs(extra or {}) do e[k] = v end
    argv.env_unset = { "TILLANDSIAS_*" }; argv.env = e; argv.timeout_ms = 60000
    local r = T:run(argv)
    local out = text.trim(r.stdout or "")
    local lines = text.lines(out)
    return lines[#lines] or "", r.code, out, r.stderr or ""
end
local function mutant(src_path, from, to, name)
    local src = fs.read(src_path) or ""
    local mut = src:gsub(from, to, 1)
    local M = T:scratch("mutant-" .. name)
    fs.write(M.rel .. "/" .. name .. ".lua", mut)
    return M.rel .. "/" .. name .. ".lua", mut ~= src
end

-- ── measure-bands ───────────────────────────────────────────────────────────
local BANDS = "scripts/lua/measure-bands.lua"
fs.write(W.rel .. "/q.jsonl", table.concat({
    '{"band":"in","corpus":"methodology","q":"how does the forge start"}',
    '{"band":"near","corpus":"code","q":"FAILME helm"}', "",
    '{"band":"far","corpus":"cheatsheets","q":"EMPTYME flibber"}' }, "\n") .. "\n")
local BARGS = { "--model", "m", "--index-dir", W.abs .. "/idx", "--questions", W.abs .. "/q.jsonl" }
local v, c, o, e = run(BANDS, BARGS)
local ROW = "in\tmethodology\t0.048\t0.0048\t0.0432\tspec\ta/048.md\thow does the forge start"
T:arm("B1 BANDS rows carry the retrieve; failed embeds are not scored",
    c == 0 and v == "ok:measure-bands:1:2" and text.contains(o, ROW)
        and text.contains(e, "EMBED-FAIL\tcode") and text.contains(e, "EMBED-EMPTY\tcheatsheets"), o .. " | " .. e)
local v1, c1 = run(BANDS, { "--index-dir", W.abs .. "/idx", "--questions", W.abs .. "/q.jsonl" })
local v2, c2 = run(BANDS, BARGS, { TILLANDSIAS_PLAN_BIN = W.abs .. "/bin/oldplan" })
T:arm("B2 BANDS missing --model refuses; a plan without spec-retrieve is could-not-run",
    c1 == 3 and v1 == "refused:measure-bands:usage:--model-required"
        and c2 == 2 and v2 == "could-not-run:measure-bands:stale-plan-binary:" .. W.abs .. "/bin/oldplan", v1 .. " | " .. v2)
local mb, applied = mutant(BANDS, 'string%.format%("%%%.4f", t1 %- t2%)', 'string.format("%%.4f", t2 - t1)', "bands")
v, c, o = run(mb, BARGS)
T:arm("B3 MUTANT a margin computed top2-top1 fails B1", applied and c == 0 and not text.contains(o, ROW), o)

v, c, o = run(BANDS, BARGS, { LC_ALL = "fr_FR.UTF-8", LC_NUMERIC = "fr_FR.UTF-8", LANG = "fr_FR.UTF-8" })
T:arm("B4 LOCALE under a comma locale the margin still prints a dot", c == 0 and text.contains(o, ROW), o)

-- ── measure-recall-at-k ─────────────────────────────────────────────────────
local RECALL = "scripts/lua/measure-recall-at-k.lua"
fs.write(W.rel .. "/q.tsv", "in\thow does the forge start\nnear\tCONTRA is helm used\n\nfar\tSILENT flibber\nin\t\n")
local RARGS = { "--index-dir", W.abs .. "/idx", "--questions", W.abs .. "/q.tsv", "--k", "2" }
v, c, o = run(RECALL, RARGS)
T:arm("R1 RECALL SUPPORTED stops at its rank; CONTRADICTION and JUDGE-EMPTY walk every rank",
    c == 0 and v == "ok:recall-at-k:3:5"
        and text.contains(o, "in\t1\tSUPPORTED\tYES/NO\ta/063.md\thow does the forge start")
        and not text.contains(o, "in\t2\t")
        and text.contains(o, "near\t2\tCONTRADICTION\tYES/YES\tb/058.md\tCONTRA is helm used")
        and text.contains(o, "far\t2\tJUDGE-EMPTY\tEMPTY/EMPTY\tb/053.md\tSILENT flibber"), o)
local hargs = { table.unpack(RARGS) }; hargs[#hargs + 1] = "--hybrid"
v, c, o = run(RECALL, hargs)
T:arm("R2 RECALL --hybrid passes the question text to spec-retrieve",
    c == 0 and text.contains(o, "in\t1\tSUPPORTED\tYES/NO\th/063.md\t"), o)
local mr; mr, applied = mutant(RECALL, 'if v == "SUPPORTED" then break end', "", "recall")
v, c, o = run(mr, RARGS)
T:arm("R3 MUTANT a walk that does not stop at SUPPORTED fails R1",
    applied and c == 0 and text.contains(o, "in\t2\t"), o)

-- ── inject-negatives ────────────────────────────────────────────────────────
local INJECT = "scripts/lua/inject-negatives.lua"
local function src_index(chunks, vectors)
    local d = T:scratch()
    fs.write(d.rel .. "/chunks.jsonl", chunks); fs.write(d.rel .. "/vectors.jsonl", vectors)
    return d
end
fs.write(W.rel .. "/neg.jsonl", '{"path":"m.yaml","kind":"methodology","key":"declined.helm","text":"Helm is not used — \\"podman\\""}\n'
    .. '{"path":"n.yaml","kind":"methodology","key":"refusal.sentinel","text":"not enough information"}\n')
local S = src_index('{"id":0,"text":"a"}\n{"id":1,"text":"b"}\n', "[1,0]\n[0,1]\n")
local DST = T:scratch().abs .. "/out"
v, c = run(INJECT, { "--src", S.abs, "--dst", DST, "--negatives", W.abs .. "/neg.jsonl", "--model", "m" })
local chunks = fs.read(DST:sub(#fixture.repo_root() + 2) .. "/chunks.jsonl") or ""
local vectors = fs.read(DST:sub(#fixture.repo_root() + 2) .. "/vectors.jsonl") or ""
T:arm("I1 INJECT appends in jq field order with the raw vector, join proven",
    c == 0 and v == "ok:inject-negatives:2+2=4"
        and text.contains(chunks, '{"id":2,"path":"m.yaml","kind":"methodology","key":"declined.helm","line_start":1,"line_end":1,"content_hash":"negative-case","text":"Helm is not used — \\"podman\\""}')
        and text.contains(vectors, ",-1.5e-05,"), v .. " | " .. chunks:sub(1, 300))
local BAD = src_index('{"id":0}\n{"id":1}\n', "[1,0]\n")
local DST2 = T:scratch().abs .. "/out"
v, c = run(INJECT, { "--src", BAD.abs, "--dst", DST2, "--negatives", W.abs .. "/neg.jsonl", "--model", "m" })
T:arm("I2 INJECT a misaligned source is blocked before anything is copied",
    c == 1 and v == "blocked:inject-negatives:source-misaligned:chunks=2:vectors=1"
        and proc.run{ argv = { "test", "-e", DST2 } }.code ~= 0, v)
local mi; mi, applied = mutant(INJECT, "vectors%[#vectors %+ 1%] = vec", "table.insert(vectors, 1, vec)", "inject")
local DST3 = T:scratch().abs .. "/out"
v, c = run(mi, { "--src", S.abs, "--dst", DST3, "--negatives", W.abs .. "/neg.jsonl", "--model", "m" })
T:arm("I3 MUTANT an append that mis-joins vectors is caught by the join proof",
    applied and c == 1 and v == "blocked:inject-negatives:last-vector-is-not-its-own-embedding:index-discarded", v)

T:finish()
