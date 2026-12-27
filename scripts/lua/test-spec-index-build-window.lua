#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2995-u4dq, order:2828-f77a, order:2812-hm9s, order:2810-m76n
--
-- test-spec-index-build-window.lua — while the spec index builds, a reader in
-- another process answers not-ready, and a builder killed with its forge does
-- not wedge the next one.
--
-- MEASURED 2026-12-12 on lenovinha (v56.12.12.1, cloud --opencode lane): the
-- MCP child and the builder agreed on FORGE_SPEC_INDEX_ROOT, yet experts_retrieve
-- answered `unsupported: no rung ...` while spec-index-ensure said
-- `skip:spec-index:already-building`. The root held .build.lock and four
-- .spec-index-ensure.* staging dirs, and no .build.progress: progress was first
-- written after the first embed batch, and a forge removed mid-build left a
-- lock whose pid (from another pid namespace) the next forge could find alive.
--
--   1 WINDOW          a reader started as a CHILD of the builder (inheriting its
--                     env, as an MCP server inherits the lane's), during the
--                     first embed request, answers not-ready:spec-index:building:0/6
--   2 NEGATIVE        the same reader with the progress file gone (the lenovinha
--                     state: lock held, no progress) answers unsupported
--   3 DEAD LOCK       a lock whose pid is dead on this host is reclaimed and the build runs
--   4 FOREIGN STALE   a lock from another host whose heartbeat is old is reclaimed
--   5 FOREIGN FRESH   NEGATIVE: a foreign lock with a fresh heartbeat is respected
--   6 OLD RULE        NEGATIVE: with the staleness window effectively infinite (the
--                     pre-fix rule, which never expired a foreign pid that looks
--                     alive here) the stale lock wedges as already-building
--   7 STAGING         a dead owner's staging dir and an old ownerless one are removed;
--                     a live owner's staging dir is kept
--   8 SAME NAME, OLD  every forge of a project has one hostname: a lock with THIS
--                     hostname, a pid alive here and an old heartbeat is reclaimed (2995-u4dq)
--   9 SAME NAME, NEW  NEGATIVE: the same lock with a fresh heartbeat is respected
--
-- Hermetic: the REAL scripts/spec-index-ensure.sh and the REAL tillandsias-plan
-- experts-retrieve reader; the chunker and curl are stubs. No model, no network.

local fixture = require "common.fixture"
local T = fixture.new("spec-index-build-window")
local SH = fixture.posix_shell()
local ROOT = fixture.repo_root()
local SRC = fs.read(ROOT .. "/scripts/spec-index-ensure.sh")
local PROBE = fs.read(ROOT .. "/scripts/plan-binary-probe.sh")
if not SRC or not PROBE then T:refuse("no-subject", "scripts/spec-index-ensure.sh or plan-binary-probe.sh unreadable") end
if not fixture.which("jq") then T:skip("no-jq") end
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:skip("no-plan-binary") end

local W = T:scratch()
fs.mkdir(W.rel .. "/co/scripts")
fs.mkdir(W.rel .. "/bin")
fs.mkdir(W.rel .. "/home")
fs.write(W.rel .. "/co/scripts/spec-index-ensure.sh", SRC)
fs.write(W.rel .. "/co/scripts/plan-binary-probe.sh", PROBE)
fs.write(W.rel .. "/chunks.jsonl", table.concat({
    '{"path":"a.md","content_hash":"h1","text":"alpha"}', '{"path":"a.md","content_hash":"h2","text":"bravo"}',
    '{"path":"b.md","content_hash":"h3","text":"charlie"}', '{"path":"b.md","content_hash":"h4","text":"delta"}',
    '{"path":"c.md","content_hash":"h5","text":"echo"}', '{"path":"c.md","content_hash":"h6","text":"foxtrot"}' }, "\n") .. "\n")
-- `plan spec-index` is the chunker stub; every other subcommand is the real binary.
fs.write(W.rel .. "/bin/plan", [=[#!/usr/bin/env bash
if [ "$1" = spec-index ]; then
  out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
  cp "$CHUNKS" "$out/chunks.jsonl"; exit 0
fi
exec "$REAL_PLAN" "$@"
]=])
-- curl stub. On the FIRST /embeddings call (the builder holds the lock and has
-- not finished a batch) it runs the reader as its own child and records the
-- answer; DROP_PROGRESS=1 removes the progress file first.
fs.write(W.rel .. "/bin/curl", [=[#!/usr/bin/env bash
o=""; w=""; d=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o="$2"; shift ;; -w) w="$2"; shift ;; -d) d="$2"; shift ;; esac; shift
done
case "$d" in @*) d="$(cat "${d#@}")" ;; esac
if [ -n "${READER_OUT:-}" ] && [ ! -e "$READER_OUT" ]; then
  [ "${DROP_PROGRESS:-}" = 1 ] && rm -f "$FORGE_SPEC_INDEX_ROOT/.build.progress"
  "$REAL_PLAN" experts-retrieve -- "what is the build window" > "$READER_OUT" 2>&1
fi
ins="${d#*\"input\":[\"}"; ins="${ins%\"]\}*}"
body='{"data":['; sep=""
while IFS= read -r s; do
  ck="$(printf %s "$s" | cksum | cut -d' ' -f1)"
  body="$body$sep{\"embedding\":[${#s},$ck]}"; sep=","
done < <(printf '%s\n' "$ins" | awk 'BEGIN{RS="\",\""} {sub(/\n$/,""); print}')
body="$body]}"
if [ -n "$o" ]; then printf '%s' "$body" > "$o"; [ -n "$w" ] && printf 200; else printf '%s' "$body"; fi
]=])
-- go.sh seeds the root (SEED_LOCK = dead | foreign-old | foreign-fresh;
-- SEED_STAGE=1) and then EXECs the ensure, so `$$` here is the ensure's pid —
-- a pid alive in this namespace, which is how a foreign pid can look.
fs.write(W.rel .. "/go.sh", [=[D="$(cd "$(dirname "$0")" && pwd)"; PATH="$D/bin:$PATH"; export TILLANDSIAS_PLAN_BIN="$D/bin/plan"
R="$FORGE_SPEC_INDEX_ROOT"; mkdir -p "$R"
dead="$(sh -c 'echo $$')"
old="$(( $(date +%s) - 7200 ))"
seed() { mkdir -p "$1"; printf '%s\n' "$2" > "$1/pid"; printf '%s\n' "$3" > "$1/host"; [ "$4" = old ] && touch -d "@$old" "$1/pid" "$1"; return 0; }
case "${SEED_LOCK:-}" in
  dead) seed "$R/.build.lock" "$dead" "$(uname -n)" new ;;
  foreign-old) seed "$R/.build.lock" "$$" other-forge old ;;
  foreign-fresh) seed "$R/.build.lock" "$$" other-forge new ;;
  same-old) seed "$R/.build.lock" "$$" "$(uname -n)" old ;;
  same-fresh) seed "$R/.build.lock" "$$" "$(uname -n)" new ;;
esac
if [ "${SEED_STAGE:-}" = 1 ]; then
  seed "$R/.spec-index-ensure.deadown" "$dead" "$(uname -n)" new
  seed "$R/.spec-index-ensure.liveown" "$$" "$(uname -n)" new
  mkdir -p "$R/.spec-index-ensure.legacy"; touch -d "@$old" "$R/.spec-index-ensure.legacy"
fi
exec "$D/co/scripts/spec-index-ensure.sh"
]=])
T:must{ "chmod", "+x", W.abs .. "/bin/plan", W.abs .. "/bin/curl", W.abs .. "/co/scripts/spec-index-ensure.sh" }

local runs = 0
local function build(o)
    runs = runs + 1
    local root = W.abs .. "/root-" .. runs
    local env = {
        CHUNKS = W.abs .. "/chunks.jsonl", REAL_PLAN = PLAN,
        READER_OUT = o.reader and (W.abs .. "/reader-" .. runs) or "",
        DROP_PROGRESS = o.drop or "", SEED_LOCK = o.lock or "", SEED_STAGE = o.stage or "",
        FORGE_SPEC_INDEX_ROOT = root, HOME = W.abs .. "/home", XDG_CACHE_HOME = W.abs .. "/home/.cache",
        TILLANDSIAS_SPEC_INDEX_CHECKOUT = W.abs .. "/co",
        TILLANDSIAS_SPEC_INDEX_STORE = W.abs .. "/store-" .. runs,
        TILLANDSIAS_SPEC_INDEX_BATCH = "2", TILLANDSIAS_SPEC_INDEX_VERIFY_SAMPLE = "0",
        TILLANDSIAS_PROJECT = "fixture", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
        TILLANDSIAS_EMBED_ENDPOINT = "http://embed-stub/v1", TILLANDSIAS_EMBED_MODEL = "stub-embed" }
    if o.stale_s then env.TILLANDSIAS_SPEC_INDEX_STALE_S = o.stale_s end
    local r = T:run{ SH, W.abs .. "/go.sh", timeout_ms = 90000,
        env_unset = { "TILLANDSIAS_*", "FORGE_SPEC_INDEX_*" }, env = env }
    if r.status ~= "exited" then return "run did not exit: " .. tostring(r.status), "", root end
    local reader = o.reader and (fs.read(W.rel .. "/reader-" .. runs) or "") or ""
    return (r.stdout or "") .. (r.stderr or ""), reader, W.rel .. "/root-" .. runs
end
local function has(s, n) return s:find(n, 1, true) ~= nil end

local out, reader = build{ reader = true }
T:arm("1 WINDOW a child reader during the first embed answers not-ready:spec-index:building:0/6",
    has(reader, "not-ready:spec-index:building:0/6") and has(out, "ok:spec-index:built:6"), out .. "\nreader: " .. reader)
out, reader = build{ reader = true, drop = "1" }
T:arm("2 NEGATIVE lock held and no progress reproduces the unsupported answer",
    has(reader, "unsupported: no rung") and not has(reader, "not-ready"), "reader: " .. reader)
out = build{ lock = "dead" }
T:arm("3 DEAD LOCK a lock whose pid is dead here is reclaimed and the build runs",
    has(out, "reclaimed stale build lock") and has(out, "ok:spec-index:built:6"), out)
out = build{ lock = "foreign-old" }
T:arm("4 FOREIGN STALE a foreign lock with an old heartbeat is reclaimed even though its pid looks alive",
    has(out, "reclaimed stale build lock") and has(out, "ok:spec-index:built:6"), out)
out = build{ lock = "foreign-fresh" }
T:arm("5 FOREIGN FRESH negative: a foreign lock with a fresh heartbeat is respected",
    has(out, "skip:spec-index:already-building") and not has(out, "reclaimed"), out)
out = build{ lock = "foreign-old", stale_s = "999999999" }
T:arm("6 OLD RULE negative: a foreign lock that never expires wedges as already-building",
    has(out, "skip:spec-index:already-building"), out)
local root
out, _, root = build{ stage = "1" }
T:arm("7 STAGING dead-owner and old ownerless staging dirs go; a live owner's stays",
    not fs.exists(root .. "/.spec-index-ensure.deadown") and not fs.exists(root .. "/.spec-index-ensure.legacy")
        and fs.exists(root .. "/.spec-index-ensure.liveown") and has(out, "ok:spec-index:built:6"), out)
out = build{ lock = "same-old" }
T:arm("8 SAME NAME, OLD a lock with this hostname, a live pid and an old heartbeat is reclaimed",
    has(out, "reclaimed stale build lock") and has(out, "ok:spec-index:built:6"), out)
out = build{ lock = "same-fresh" }
T:arm("9 SAME NAME, NEW negative: a live builder's fresh lock is respected",
    has(out, "skip:spec-index:already-building") and not has(out, "reclaimed"), out)
T:finish()
