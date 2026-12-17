#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2810-m76n
--
-- test-spec-index-store-persists-across-forges.lua — the per-chunk embedding
-- store survives the forge and the run.
--
-- MEASURED 2026-12-11 on yolanda-windows: every cold forge launch logged
-- `spec-index:delta reused=0 embed=32850 of 32850` (~34 min). Nothing was
-- published until the last batch, so a forge closed mid-build lost all of it.
--
--   1 COLD      run 1 embeds every chunk
--   2 WARM      a fresh index root (a new forge) with the same store embeds 0
--   3 EDIT      a one-file edit embeds only that file's chunks
--   4 STOP      SIGTERM mid-run: no further /embeddings request, finished batches persisted
--   5 RESUME    the next run embeds only what the stopped run had not
--   6 NEGATIVE  a changed embedder id re-embeds everything
--   7 DIMS      a dims change behind the same id is refused, never mixed
--
-- Hermetic: the REAL scripts/spec-index-ensure.sh in a scratch checkout; the
-- chunker and curl are stubs (vector = [length, cksum] of the sent string). CPU
-- only, no model, no network.

local fixture = require "common.fixture"
local T = fixture.new("spec-index-store-persists-across-forges")
local SH = fixture.posix_shell()
local ROOT = fixture.repo_root()
local SRC = fs.read(ROOT .. "/scripts/spec-index-ensure.sh")
local PROBE = fs.read(ROOT .. "/scripts/plan-binary-probe.sh")
if not SRC or not PROBE then T:refuse("no-subject", "scripts/spec-index-ensure.sh or plan-binary-probe.sh unreadable") end
if not fixture.which("jq") then T:skip("no-jq") end

local W = T:scratch()
fs.mkdir(W.rel .. "/co/scripts")
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/co/scripts/spec-index-ensure.sh", SRC)
fs.write(W.rel .. "/co/scripts/plan-binary-probe.sh", PROBE)
fs.write(W.rel .. "/bin/plan", [=[#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
cp "$CHUNKS" "$out/chunks.jsonl"
]=])
-- curl stub. Logs one line per /embeddings call to $CALLS. STOP_AT=k sends
-- SIGTERM to the ensure on call k and hangs, like a slow embedder.
-- EXTRA_DIM=1 appends a third element (a model swapped behind the same id).
fs.write(W.rel .. "/bin/curl", [=[#!/usr/bin/env bash
o=""; w=""; d=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o="$2"; shift ;; -w) w="$2"; shift ;; -d) d="$2"; shift ;; esac; shift
done
case "$d" in @*) d="$(cat "${d#@}")" ;; esac
echo call >> "$CALLS"
n=$(wc -l < "$CALLS")
if [ -n "${STOP_AT:-}" ] && [ "$n" -ge "$STOP_AT" ]; then kill -TERM "$PPID"; sleep 5; exit 28; fi
ins="${d#*\"input\":[\"}"; ins="${ins%\"]\}*}"
body='{"data":['; sep=""
while IFS= read -r s; do
  ck="$(printf %s "$s" | cksum | cut -d' ' -f1)"
  body="$body$sep{\"embedding\":[${#s},$ck${EXTRA_DIM:+,1}]}"; sep=","
done < <(printf '%s\n' "$ins" | awk 'BEGIN{RS="\",\""} {sub(/\n$/,""); print}')
body="$body]}"
if [ -n "$o" ]; then printf '%s' "$body" > "$o"; [ -n "$w" ] && printf 200; else printf '%s' "$body"; fi
]=])
fs.write(W.rel .. "/go.sh", [=[D="$(cd "$(dirname "$0")" && pwd)"; PATH="$D/bin:$PATH"; export TILLANDSIAS_PLAN_BIN="$D/bin/plan"
exec "$D/co/scripts/spec-index-ensure.sh"
]=])
T:must{ "chmod", "+x", W.abs .. "/bin/plan", W.abs .. "/bin/curl", W.abs .. "/co/scripts/spec-index-ensure.sh" }

-- Six chunks over three files (two per file); hashes follow the text.
local function chunks(edit)
    local words = { "alpha one", "bravo two", "charlie three", "delta four", "echo five", "foxtrot six" }
    if edit then words[3], words[4] = "charlie edited", "delta edited" end
    local l = {}
    for i, w in ipairs(words) do
        l[#l + 1] = '{"path":"f' .. math.floor((i + 1) / 2) .. '.md","content_hash":"' .. w:gsub(" ", "_") .. '","text":"' .. w .. '"}'
    end
    return table.concat(l, "\n") .. "\n"
end

local runs = 0
local function build(o)
    runs = runs + 1
    fs.write(W.rel .. "/chunks-" .. runs .. ".jsonl", chunks(o.edit))
    local calls = W.abs .. "/calls-" .. runs
    local r = T:run{ SH, W.abs .. "/go.sh", timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "FORGE_SPEC_INDEX_*" },
        env = {
            CHUNKS = W.abs .. "/chunks-" .. runs .. ".jsonl", CALLS = calls,
            STOP_AT = o.stop_at or "", EXTRA_DIM = o.extra_dim or "",
            FORGE_SPEC_INDEX_ROOT = W.abs .. "/root-" .. runs,   -- a fresh forge tmp every run
            TILLANDSIAS_SPEC_INDEX_STORE = W.abs .. "/" .. o.store,
            TILLANDSIAS_SPEC_INDEX_BATCH = "2",
            TILLANDSIAS_SPEC_INDEX_VERIFY_SAMPLE = "0",
            TILLANDSIAS_PROJECT = "fixture", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
            TILLANDSIAS_EMBED_ENDPOINT = "http://embed-stub/v1",
            TILLANDSIAS_EMBED_MODEL = o.model or "stub-embed" } }
    if r.status ~= "exited" then return "run did not exit: " .. tostring(r.status), 0 end
    local cf = W.rel .. "/calls-" .. runs
    local n = fs.exists(cf) and #text.lines(fs.read(cf) or "") or 0
    return (r.stdout or "") .. (r.stderr or ""), n
end
local function has(o, s) return o:find(s, 1, true) ~= nil end

local o = build{ store = "s1" }
T:arm("1 COLD run 1 embeds every chunk", has(o, "reused=0 embed=6 of 6") and has(o, "ok:spec-index:built:6"), o)
o = build{ store = "s1" }
T:arm("2 WARM a fresh forge root with the same store embeds 0", has(o, "reused=6 embed=0 of 6") and has(o, "ok:spec-index:built:6"), o)
o = build{ store = "s1", edit = true }
T:arm("3 EDIT a one-file edit embeds only its chunks", has(o, "reused=4 embed=2 of 6") and has(o, "ok:spec-index:built:6"), o)

local calls
o, calls = build{ store = "s2", stop_at = "3" }
-- count persisted lines across the store's key dirs
local stored = -1
local sdir = o:match("spec%-index:store=([^\n]+)")
if sdir then stored = #text.lines(fs.read(sdir .. "/vectors.tsv") or "") end
T:arm("4 STOP SIGTERM mid-run sends no further batch and keeps the finished ones",
    has(o, "blocked:spec-index:stopped") and calls == 3 and stored == 4,
    o .. "\ncalls=" .. calls .. " stored=" .. stored)
o = build{ store = "s2" }
T:arm("5 RESUME the next run embeds only what the stopped run had not", has(o, "reused=4 embed=2 of 6") and has(o, "ok:spec-index:built:6"), o)
o = build{ store = "s2", model = "other-embed" }
T:arm("6 NEGATIVE a changed embedder id re-embeds everything", has(o, "reused=0 embed=6 of 6"), o)
o = build{ store = "s2", edit = true, extra_dim = "1" }
T:arm("7 DIMS a dims change behind the same id is refused, never mixed", has(o, "blocked:spec-index:store-dims-changed-2-to-3"), o)
T:finish()
