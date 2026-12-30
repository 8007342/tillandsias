#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-wtgt, order:2657-393q
--
-- test-spec-index-delta-identity-uses-doc-prefix.lua — the delta refresh's
-- identity sample embeds a reused chunk EXACTLY as the build did, document
-- prefix included, so a correct cache is accepted and a wrong one refused.
--
-- MEASURED 2026-12-07 on doris: every forge's second spec-index build refused
-- with blocked:spec-index:delta-identity-mismatch-at-chunk-5 while 31,540 of
-- 31,581 chunks were reusable. The build embeds `$TILLANDSIAS_EMBED_DOC_PREFIX
-- + text`; the identity probe sent the bare text. With a prefix set, the probe
-- compared embeddings of two different strings and could never match, so the
-- delta path was dead and every refresh fell back to nothing.
--
--   1 NO-PREFIX  control: a delta without a prefix reuses and verifies
--   2 PREFIX     the same delta with a prefix reuses and verifies (the bug)
--   3 WRONG      a reused vector that is not its chunk's is still refused
--   4 NEAR       2869-6ken: a reused vector equal to its chunk's in all but the
--                last bits (cosine 0.99999) is ACCEPTED — measured on macuahuitl
--                2026-12-14, pub~single 0.999991 on nomic-embed-text/CUDA, and the
--                byte compare refused every delta there, so the index went stale
--   5 DIMS       a reused vector of another length is refused, never compared
--
-- Hermetic: the REAL scripts/spec-index-ensure.sh runs from a scratch
-- checkout; the chunker (TILLANDSIAS_PLAN_BIN) and curl are stubs. The stub
-- embedding of a string is [length, cksum] of the exact string sent, so a
-- prefixed and an unprefixed text never share a vector.
--
-- Usage: tillandsias-plan script run scripts/lua/test-spec-index-delta-identity-uses-doc-prefix.lua

local fixture = require "common.fixture"
local T = fixture.new("spec-index-delta-identity-uses-doc-prefix")
local SH = fixture.posix_shell()
local SRC = fs.read("scripts/spec-index-ensure.sh")
local PROBE = fs.read("scripts/plan-binary-probe.sh")
if not SRC or not PROBE then T:refuse("no-subject", "scripts/spec-index-ensure.sh or plan-binary-probe.sh unreadable") end
if not fixture.which("jq") then T:skip("no-jq") end

local W = T:scratch()
fs.mkdir(W.rel .. "/co/scripts")
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/co/scripts/spec-index-ensure.sh", SRC)
fs.write(W.rel .. "/co/scripts/plan-binary-probe.sh", PROBE)

-- Chunker stub: `spec-index --root R --out D` copies $CHUNKS to D/chunks.jsonl.
fs.write(W.rel .. "/bin/plan", [=[#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
cp "$CHUNKS" "$out/chunks.jsonl"
]=])

-- curl stub: an OpenAI-shape /embeddings. Inputs are plain words (no quotes or
-- escapes), so the payload splits on `","`. Vector = [length, cksum].
fs.write(W.rel .. "/bin/curl", [=[#!/usr/bin/env bash
o=""; w=""; d=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o="$2"; shift ;; -w) w="$2"; shift ;; -d) d="$2"; shift ;; esac; shift
done
case "$d" in @*) d="$(cat "${d#@}")" ;; esac
ins="${d#*\"input\":[\"}"; ins="${ins%\"]\}*}"
body='{"data":['; sep=""
while IFS= read -r s; do
  ck="$(printf %s "$s" | cksum | cut -d' ' -f1)"
  body="$body$sep{\"embedding\":[${#s},$ck]}"; sep=","
done < <(printf '%s\n' "$ins" | awk 'BEGIN{RS="\",\""} {sub(/\n$/,""); print}')
body="$body]}"
if [ -n "$o" ]; then printf '%s' "$body" > "$o"; [ -n "$w" ] && printf 200; else printf '%s' "$body"; fi
]=])
-- PATH is set inside the shell: a drive-letter path (C:/...) in PATH splits on its colon.
fs.write(W.rel .. "/go.sh", [=[D="$(cd "$(dirname "$0")" && pwd)"; PATH="$D/bin:$PATH"; export TILLANDSIAS_PLAN_BIN="$D/bin/plan"
exec "$D/co/scripts/spec-index-ensure.sh"
]=])
T:must{ "chmod", "+x", W.abs .. "/bin/plan", W.abs .. "/bin/curl", W.abs .. "/co/scripts/spec-index-ensure.sh" }

local function chunks(words)
    local l = {}
    for i, w in ipairs(words) do l[#l + 1] = '{"content_hash":"h' .. i .. '","text":"' .. w .. '"}' end
    return table.concat(l, "\n") .. "\n"
end
local FIRST = chunks({ "alpha one", "bravo two", "charlie three", "delta four", "echo five", "foxtrot six" })
local SECOND = chunks({ "alpha one", "bravo two", "charlie three", "delta four", "echo five", "foxtrot six", "golf seven" })

local runs = 0
local function build(idx, chunk_text, prefix)
    runs = runs + 1
    local c = W.rel .. "/chunks-" .. runs .. ".jsonl"
    fs.write(c, chunk_text)
    local r = T:run{ SH, W.abs .. "/go.sh", timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "FORGE_SPEC_INDEX_*" },
        env = {
            CHUNKS = W.abs .. "/chunks-" .. runs .. ".jsonl",
            FORGE_SPEC_INDEX_ROOT = W.abs .. "/" .. idx,
            TILLANDSIAS_PROJECT = "fixture", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
            TILLANDSIAS_EMBED_ENDPOINT = "http://embed-stub/v1",
            TILLANDSIAS_EMBED_MODEL = "stub-embed",
            TILLANDSIAS_EMBED_DOC_PREFIX = prefix } }
    return (r.stdout or "") .. (r.stderr or "")
end

-- tamper: "wrong" swaps chunk 2's vector for another; "near" nudges its
-- checksum component by 1 (relative 1e-9: the last-bits drift of a GPU
-- embedder); "dims" appends a component.
local function delta(idx, prefix, tamper)
    local o1 = build(idx, FIRST, prefix)
    if not o1:find("ok:spec-index:built:6", 1, true) then return "first build: " .. o1 end
    if tamper then
        local cur = text.trim(fs.read(W.rel .. "/" .. idx .. "/current") or "")
        local vp = W.rel .. "/" .. idx .. "/" .. cur .. "/vectors.jsonl"
        local v = text.lines(fs.read(vp) or "")
        if tamper == "wrong" then v[2] = "[1,1]"
        elseif tamper == "near" then
            local a, b = v[2]:match("^%[(%d+),(%d+)%]$")
            v[2] = "[" .. a .. "," .. tostring(math.tointeger(tonumber(b) + 1)) .. "]"
        elseif tamper == "dims" then v[2] = v[2]:gsub("%]$", ",0]") end
        fs.write(vp, table.concat(v, "\n") .. "\n")
    end
    return build(idx, SECOND, prefix)
end

local o = delta("idx-noprefix", "")
T:arm("1 NO-PREFIX a delta without a prefix reuses and verifies",
    o:find("reused=6 embed=1", 1, true) and o:find("identity-verified=5", 1, true) and o:find("ok:spec-index:built:7", 1, true), o)
o = delta("idx-prefix", "search_document: ")
T:arm("2 PREFIX a delta with a document prefix reuses and verifies",
    o:find("reused=6 embed=1", 1, true) and o:find("identity-verified=5", 1, true) and o:find("ok:spec-index:built:7", 1, true), o)
o = delta("idx-wrong", "search_document: ", "wrong")
T:arm("3 WRONG a reused vector that is not its chunk's is refused",
    o:find("blocked:spec-index:delta-identity-mismatch-at-chunk-2", 1, true) ~= nil, o)
o = delta("idx-near", "search_document: ", "near")
T:arm("4 NEAR a reused vector within cosine 0.999 of its chunk's re-embed is accepted (2869-6ken)",
    o:find("identity-verified=5", 1, true) and o:find("ok:spec-index:built:7", 1, true), o)
o = delta("idx-dims", "search_document: ", "dims")
T:arm("5 DIMS a reused vector of another length is refused",
    o:find("blocked:spec-index:delta-identity-mismatch-at-chunk-2", 1, true) ~= nil, o)
T:finish()
