#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59, order:824-6qxh
-- @env PATH HOME TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_BIN
--
-- inject-negatives.lua — clone an index and append "declined alternative"
-- chunks. Ported from scripts/refusal-calibration/inject-negatives.sh.
--
-- THE HYPOTHESIS UNDER TEST. A retrieval system cannot refuse by similarity
-- because in-corpus and near-miss score bands overlap. The proposal is to make
-- refusal a RETRIEVAL result: put the refusal in the corpus, so an out-of-corpus
-- question retrieves a chunk that says so. A generic "I don't know" chunk has no
-- topic and loses to everything; "Tillandsias does not use Helm; it deploys with
-- podman and git mirrors" is topical about Helm, can win a Helm question, and
-- returns something TRUE rather than merely withholding.
--
-- ALIGNMENT IS THE HAZARD. chunks.jsonl and vectors.jsonl are LINE-POSITIONAL:
-- line N of one belongs to line N of the other. A mis-joined append silently
-- attaches every negative chunk's text to the wrong vector, and the result
-- still loads and retrieves. So the count is asserted on both sides before and
-- after, and the last vector is re-embedded to prove the join.
--
-- Fidelity: each vector is the RAW array text the server returned (never
-- re-encoded), and each chunk line is built in the .sh's jq field order.
-- --dst may be outside the repository (indexes live under ~/.cache): writes go
-- through `tee`, not fs.write. --dst is replaced if it exists.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/inject-negatives.lua -- \
--       --src IDX --dst NEW_IDX --negatives N.jsonl --model M
--
-- Verdict:
--   ok:inject-negatives:<src>+<added>=<total>                 0
--   blocked:inject-negatives:<why>                            1
--   refused:inject-negatives:usage:<why>                      3

local H = require "common.embed_http"

local SRC, DST, NEG, MODEL = "", "", "", ""
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--src" or a == "--dst" or a == "--negatives" or a == "--model" then
        if arg[i + 1] == nil then verdict.emit("refused:inject-negatives:usage:" .. a .. "-needs-a-value", 3) end
        local v = arg[i + 1]
        if a == "--src" then SRC = v elseif a == "--dst" then DST = v elseif a == "--negatives" then NEG = v else MODEL = v end
        i = i + 2
    else verdict.emit("refused:inject-negatives:usage:unknown-argument:" .. a, 3) end
end
for _, p in ipairs({ { SRC, "--src" }, { DST, "--dst" }, { NEG, "--negatives" }, { MODEL, "--model" } }) do
    if p[1] == "" then verdict.emit("refused:inject-negatives:usage:" .. p[2] .. "-required", 3) end
end
local function isdir(p) return proc.run{ argv = { "test", "-d", p }, timeout_ms = 5000 }.code == 0 end
if not isdir(SRC) then verdict.emit("refused:inject-negatives:usage:no-such-index:" .. SRC, 3) end
local ENDPOINT = env.get("TILLANDSIAS_INFERENCE_ENDPOINT") or ""
if ENDPOINT == "" then ENDPOINT = "http://127.0.0.1:11434" end

local function count(path) -- newline count, as wc -l
    local body = H.read(path)
    if not body then return nil end
    local _, n = body:gsub("\n", "")
    return n, body
end
local function discard(why)
    proc.run{ argv = { "rm", "-rf", DST }, timeout_ms = 60000 }
    verdict.emit("blocked:inject-negatives:" .. why .. ":index-discarded", 1)
end

local src_c = count(SRC .. "/chunks.jsonl")
local src_v = count(SRC .. "/vectors.jsonl")
if not src_c or not src_v then verdict.emit("blocked:inject-negatives:source-index-unreadable", 1) end
if src_c ~= src_v then
    verdict.emit(string.format("blocked:inject-negatives:source-misaligned:chunks=%d:vectors=%d", src_c, src_v), 1)
end
local negbody = H.read(NEG)
if not negbody then verdict.emit("refused:inject-negatives:usage:no-such-negatives:" .. NEG, 3) end

proc.run{ argv = { "rm", "-rf", DST }, timeout_ms = 60000 }
proc.run{ argv = { "mkdir", "-p", DST }, timeout_ms = 10000 }
for _, f in ipairs({ "chunks.jsonl", "vectors.jsonl" }) do
    local r = proc.run{ argv = { "cp", SRC .. "/" .. f, DST .. "/" .. f }, timeout_ms = 300000 }
    if r.code ~= 0 then discard("copy-failed:" .. f) end
end

local function s(v) if v == nil then return "null" end return json.encode(tostring(v)) end
local next_id, added, chunks, vectors = src_c, 0, {}, {}
for _, line in ipairs(H.lines(negbody)) do
    local ok, rec = pcall(json.parse, line)
    if not ok or type(rec) ~= "table" then discard("unparseable-negative-line") end
    local vec = H.embed(ENDPOINT, MODEL, tostring(rec.text), { fail = true })
    if not vec then discard("embedding-failed:" .. tostring(rec.key)) end
    chunks[#chunks + 1] = "{" .. table.concat({
        '"id":' .. next_id, '"path":' .. s(rec.path), '"kind":' .. s(rec.kind), '"key":' .. s(rec.key),
        '"line_start":1', '"line_end":1', '"content_hash":"negative-case"', '"text":' .. s(rec.text) }, ",") .. "}"
    vectors[#vectors + 1] = vec
    next_id = next_id + 1
    added = added + 1
end
if added > 0 then
    if not H.write(DST .. "/chunks.jsonl", table.concat(chunks, "\n") .. "\n", true) then discard("append-failed:chunks") end
    if not H.write(DST .. "/vectors.jsonl", table.concat(vectors, "\n") .. "\n", true) then discard("append-failed:vectors") end
end

local dst_c, cbody = count(DST .. "/chunks.jsonl")
local dst_v, vbody = count(DST .. "/vectors.jsonl")
if dst_c ~= dst_v then discard(string.format("result-misaligned:chunks=%s:vectors=%s", tostring(dst_c), tostring(dst_v))) end
if dst_c ~= src_c + added then discard(string.format("expected-%d-lines-got-%s", src_c + added, tostring(dst_c))) end

-- Positive proof of join, not just of count: the LAST chunk's vector must be
-- the embedding of the LAST chunk's own text. Equal counts are satisfied by a
-- perfectly shifted file, which is the failure this is here to catch.
local clines, vlines = H.lines(cbody), H.lines(vbody)
local okl, last = pcall(json.parse, clines[#clines] or "")
local expect = okl and type(last) == "table" and H.embed(ENDPOINT, MODEL, tostring(last.text)) or nil
if expect ~= vlines[#vlines] then discard("last-vector-is-not-its-own-embedding") end

print(string.format("inject-negatives: %d + %d = %d chunks, alignment and join verified", src_c, added, dst_c))
verdict.emit(string.format("ok:inject-negatives:%d+%d=%d", src_c, added, dst_c), 0)
