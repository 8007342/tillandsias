#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2918-h7xz, order:802-2536, order:793-qc6q
--
-- test-bench-accel-lane.lua — bench-accel-lane.lua measures what it says and labels
-- the arm by what the lane REPORTED. curl is a stub; nothing is contacted.
--
--   1 the JSON: suite, sample size, p50 chars, one median and one failure count per rep
--   2 the sample is the first N chunks longer than 40 characters, in corpus order
--   3 decode and prefill come from the server's own counters, one per rep
--   4 every generate rep sends a distinct prompt (the prefill cache, 2026-09-03)
--   5 lane_observed reads the GENERATE model's residency: gpu, cpu, partial, unloaded
--   6 --force-lane cpu evicts first (keep_alive 0) and sends num_gpu 0 on every rep
--   7 no corpus refuses with code 2; an unknown argument refuses with code 2
--   8 the port prints the object the .sh printed on this stub (recorded at 5b086cdab)
--   9 a corpus outside the checkout is read (the real one always is)
--
-- Usage: tillandsias-plan script run scripts/lua/test-bench-accel-lane.lua
-- Verdict: ok:bench-accel-lane:<n> arms | violation:bench-accel-lane:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("bench-accel-lane")
local sh = require "common.shell"
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = ROOT .. "/scripts/lua/bench-accel-lane.lua"
local d = T:scratch()
fs.mkdir(d.rel .. "/bin")

-- The runner hands a child only the variables its script declares, so the stub
-- is configured by files: @DIR@/residency picks the /api/ps answer, and every
-- generate body is appended to @DIR@/gen.log.
local STUB = [==[#!/usr/bin/env bash
url=""; data=""; w=""
while [ $# -gt 0 ]; do case "$1" in -d) shift; data="$1" ;; -w) shift; w="$1" ;; http*) url="$1" ;; esac; shift; done
case "$data" in @-) data="$(cat)" ;; @*) data="$(cat "${data#@}")" ;; esac
body=""
case "$url" in
    */api/tags) body='{"models":[]}' ;;
    */v1/embeddings) body='{"data":[{"embedding":[0.0]}]}' ;;
    */api/generate)
        printf '%s\n' "$data" >>"@DIR@/gen.log"
        body='{"prompt_eval_count":100,"prompt_eval_duration":1000000000,"eval_count":200,"eval_duration":10000000000}' ;;
    */api/ps)
        case "$(cat "@DIR@/residency" 2>/dev/null)" in
            gpu)     body='{"models":[{"name":"nomic-embed-text","size":7,"size_vram":7},{"name":"qwen2.5:0.5b","size":100,"size_vram":100}]}' ;;
            partial) body='{"models":[{"name":"qwen2.5:0.5b","size":100,"size_vram":50}]}' ;;
            cpu)     body='{"models":[{"name":"nomic-embed-text","size":7,"size_vram":7},{"name":"qwen2.5:0.5b","size":100,"size_vram":0}]}' ;;
            *)       body='{"models":[{"name":"nomic-embed-text","size":7,"size_vram":7}]}' ;;
        esac ;;
    *) exit 22 ;;
esac
if [ -n "$w" ]; then printf '0.004'; else printf '%s' "$body"; fi
exit 0
]==]
STUB = STUB:gsub("@DIR@", d.abs)
fs.write(d.rel .. "/bin/curl", STUB)

-- A corpus: two short chunks the sample must skip, then six real ones.
local rows = {}
local function chunk(t) rows[#rows + 1] = json.encode({ text = t }) end
chunk("short"); chunk("also too short to count")
for i = 1, 6 do chunk(string.rep("chunk " .. i .. " of the corpus ", i + 2)) end
fs.write(d.rel .. "/chunks.jsonl", table.concat(rows, "\n") .. "\n")

-- The subject runs with the stub curl first on PATH and none of the operator's
-- TILLANDSIAS_BENCH_* settings (a set LOCUS would change the recorded object).
local LAUNCH = [[
chmod +x bin/curl
export PATH="$PWD/bin:$PATH"
unset TILLANDSIAS_BENCH_ENDPOINT TILLANDSIAS_BENCH_CHUNKS TILLANDSIAS_BENCH_LOCUS
p="$1"; shift
exec "$p" script run "$@"
]]
local function launch(args)
    local a = { PLAN, SUBJECT, "--" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    return sh.run("bench-accel-lane-subject", LAUNCH, { args = a, cwd = d.abs,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, timeout_ms = 120000 })
end
local function run(residency, ...)
    fs.write(d.rel .. "/residency", residency)
    fs.write(d.rel .. "/gen.log", "")
    local args = { "--chunks", d.abs .. "/chunks.jsonl", "--endpoint", "http://stub" }
    for _, a in ipairs({ ... }) do args[#args + 1] = a end
    local r = launch(args)
    local outp = r.stdout or ""
    local obj
    for l in outp:gmatch("[^\n]+") do
        if l:sub(1, 1) == "{" then local ok, v = pcall(json.parse, l); if ok then obj = v end end
    end
    local gens = {}
    for l in fs.read(d.rel .. "/gen.log"):gmatch("[^\n]+") do
        local ok, v = pcall(json.parse, l); if ok then gens[#gens + 1] = v end
    end
    return obj or {}, gens, "rc=" .. tostring(r.code) .. " " .. outp:sub(1, 600) .. (r.stderr or ""):sub(1, 300), r.code
end

local o, gens, why = run("gpu", "--lane", "gpu", "--n", "4", "--reps", "2")
local e, g, s = o.embed or {}, o.generate or {}, o.sample or {}
T:arm("1 suite, sample, one median and one failure count per rep",
    o.workload_suite == "802-2536-v1" and o.lane_requested == "gpu" and s.chunks == 4 and s.reps == 2
    and #(e.ms_per_chunk_median_per_rep or {}) == 2 and #(e.failed_requests_per_rep or {}) == 2
    and (e.failed_requests_per_rep or {})[1] == 0 and (e.ms_per_chunk_median_per_rep or {})[1] >= 0, why)
-- chunks 1..4 have lengths 3,4,5,6 repetitions of "chunk i of the corpus " (22 chars): 66 88 110 132 -> p50 a[3] = 110
T:arm("2 the sample is the first N long chunks, p50 by sorted position", s.p50_chars == 110, "p50=" .. tostring(s.p50_chars) .. " " .. why)
local dt, pt = g.decode_tps_per_rep or {}, g.prefill_tps_per_rep or {}
T:arm("3 decode and prefill from the server's counters, one per rep",
    #dt == 2 and dt[1] == 20 and dt[2] == 20 and #pt == 2 and pt[1] == 100, why)
T:arm("4 a distinct prompt per generate rep", #gens == 2 and gens[1].prompt ~= gens[2].prompt, #gens .. " " .. why)
local function observed(res) local x = run(res, "--lane", "gpu", "--n", "1", "--reps", "1"); return tostring(x.lane_observed) end
T:arm("5a gpu-resident from the generate model, not the embedder", o.lane_observed == "gpu-resident:100/100", tostring(o.lane_observed))
T:arm("5b cpu-resident", observed("cpu") == "cpu-resident:0/100", observed("cpu"))
T:arm("5c gpu-partial", observed("partial") == "gpu-partial:50/100", observed("partial"))
T:arm("5d unloaded when only the embedder is resident", observed("none") == "unloaded", observed("none"))
local _, fg, fwhy = run("cpu", "--lane", "cpu", "--force-lane", "--n", "1", "--reps", "2")
local evict, opts_ok = fg[1] or {}, #fg == 3
for i = 2, #fg do opts_ok = opts_ok and type(fg[i].options) == "table" and fg[i].options.num_gpu == 0 and fg[i].options.num_predict == 64 end
T:arm("6 --force-lane cpu evicts first, then num_gpu 0 on every rep", evict.keep_alive == 0 and evict.prompt == nil and opts_ok, #fg .. " " .. fwhy)
fs.write(d.rel .. "/empty.jsonl", "")
local r7 = proc.run{ argv = { PLAN, "script", "run", SUBJECT, "--", "--lane", "cpu", "--chunks", d.abs .. "/empty.jsonl" }, timeout_ms = 60000 }
local r7b = proc.run{ argv = { PLAN, "script", "run", SUBJECT, "--", "--lane", "cpu", "--bogus" }, timeout_ms = 60000 }
T:arm("7 no corpus and an unknown argument both refuse with code 2", r7.code == 2 and r7b.code == 2,
    tostring(r7.code) .. " " .. tostring(r7b.code) .. " " .. (r7.stdout or "") .. (r7.stderr or ""):sub(1, 200))
-- 9: the real corpus lives outside the checkout (the spec-index store, tmpfs);
-- a port that read it with fs.* would refuse every real run.
local outside = text.trim(proc.run{ argv = { "mktemp", "-d" } }.stdout or "")
proc.run{ argv = { "cp", d.abs .. "/chunks.jsonl", outside .. "/chunks.jsonl" } }
fs.write(d.rel .. "/residency", "gpu")
local r9 = launch({ "--chunks", outside .. "/chunks.jsonl", "--endpoint", "http://stub", "--lane", "gpu", "--n", "1", "--reps", "1" })
proc.run{ argv = { "rm", "-rf", outside } }
T:arm("9 a corpus outside the checkout is read", r9.code == 0 and (r9.stdout or ""):find('"chunks"%s*:%s*1[,}]') ~= nil,
    "rc=" .. tostring(r9.code) .. " " .. (r9.stdout or ""):sub(1, 300) .. (r9.stderr or ""):sub(1, 300))
-- 8: recorded from scripts/bench-accel-lane.sh on this stub with --lane gpu --n 4 --reps 2.
-- The embed medians are wall-clock and the endpoint is the stub; both are left out.
local RECORDED = {
    workload_suite = "802-2536-v1", locus = json.null, lane_requested = "gpu", lane_observed = "gpu-resident:100/100",
    sample = { chunks = 4, p50_chars = 110, reps = 2, source = "spec-index chunks.jsonl" },
    embed = { model = "nomic-embed-text", failed_requests_per_rep = { 0, 0 } },
    generate = { model = "qwen2.5:0.5b", decode_tps_per_rep = { 20, 20 }, prefill_tps_per_rep = { 100, 100 } },
}
local function same(a, b, path)
    if type(a) ~= type(b) then return false, path end
    if type(a) ~= "table" then return a == b, path end
    for k, v in pairs(a) do
        if k ~= "ms_per_chunk_median_per_rep" and k ~= "endpoint" then
            local ok, p = same(v, b[k], path .. "." .. tostring(k)); if not ok then return false, p end
        end
    end
    for k in pairs(b) do if a[k] == nil and k ~= "ms_per_chunk_median_per_rep" and k ~= "endpoint" then return false, path .. "." .. tostring(k) end end
    return true, path
end
local ok8, where = same(RECORDED, o, "")
T:arm("8 the object the .sh printed on this stub", ok8, "differs at " .. tostring(where) .. " " .. why)
T:finish()
