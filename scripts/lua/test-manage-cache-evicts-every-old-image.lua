#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:podman-image-eviction, spec:disk-usage-detection, gap:TR-006, order:2616-epjf
-- @env PATH HOME
--
-- test-manage-cache-evicts-every-old-image.lua — scripts/manage-cache.sh, run
-- by tillandsias-headless at every startup (main.rs run_disk_usage_check),
-- must evict EVERY old tillandsias image while the disk stays over threshold.
--
-- Stacked faults, measured 2026-12-05 (yoga) by fixing one at a time; each hid
-- the next, so the startup eviction has never deleted an image:
--   1. The jq filter `.Names[]? | startswith("tillandsias-")`. Real podman
--      names are "localhost/tillandsias-…" (0 matches on yoga's real store),
--      so the candidate list was always empty: "No old cached images".
--   2. `while IFS= read -r image_id created_epoch` — an EMPTY IFS splits
--      nothing, so image_id was the whole "<id> <epoch>" line and every
--      `podman rmi "<id> <epoch>"` failed.
--   3. `((deleted_count++))` under `set -e` evaluates to 0 from 0 — a failed
--      command. INERT here: main calls `if ! evict_old_images`, and errexit
--      is off inside a function run as an `if` condition. Replaced anyway
--      (x=$((x+1))) so the shape does not survive a refactor that calls it
--      bare; no arm can red on it in this caller.
-- With only fault 1 fixed, arm 1 shows three rejected "<id> <epoch>" ids.
-- The fake podman takes the real "localhost/" name shape.
--
--   1 ALL     over threshold the whole time: all three old tillandsias images
--             are rmi'd with bare ids, the young one and the non-tillandsias
--             one are not, rc 0, and the summary says "deleted 3"
--   2 STOP    once df reports under threshold, eviction stops (only the oldest
--             is removed) — the loop's own exit, not a crash
--   3 UNDER   under threshold from the start: no rmi at all, rc 0
--
-- Hermetic: fake podman / df / mountpoint on PATH, a scratch PODMAN_STORAGE;
-- jq is the host's (manage-cache resolves it through tool-dispatch).
--
-- GRAMMAR ok:manage-cache-evicts-every-old-image:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("manage-cache-evicts-every-old-image")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local SUBJECT = ROOT .. "/scripts/manage-cache.sh"

if not fixture.which("jq") then T:skip("no-jq — manage-cache.sh parses podman's JSON with jq") end

local d = T:scratch()
fs.mkdir(d.rel .. "/bin")
fs.mkdir(d.rel .. "/storage")

-- Three tillandsias images older than the 30-day window (oldest first by
-- Created), one young tillandsias image, one old non-tillandsias image.
local IMAGES = [[
[{"ID":"sha256:c3c3c3c3c3c3","Names":["localhost/tillandsias-forge:v3"],"Created":"2020-03-01T00:00:00Z"},
 {"ID":"sha256:a1a1a1a1a1a1","Names":["localhost/tillandsias-forge:v1"],"Created":"2020-01-01T00:00:00Z"},
 {"ID":"sha256:b2b2b2b2b2b2","Names":["localhost/tillandsias-git:v2"],"Created":"2020-02-01T00:00:00Z"},
 {"ID":"sha256:d4d4d4d4d4d4","Names":["localhost/tillandsias-proxy:new"],"Created":"2099-01-01T00:00:00Z"},
 {"ID":"sha256:e5e5e5e5e5e5","Names":["docker.io/library/alpine:3"],"Created":"2019-01-01T00:00:00Z"}]
]]
fs.write(d.rel .. "/images.json", IMAGES)

-- fake podman: `images --format=json` serves the list; `rmi <id>` accepts only
-- a bare id (what a correct caller passes), records it, and bumps the deletion
-- count that fake df reads.
fs.write(d.rel .. "/bin/podman", [=[#!/usr/bin/env bash
D="$FAKE_DIR"
case "$1" in
  images)
    if [ "$2" = "--format=json" ]; then cat "$D/images.json"; exit 0; fi
    exit 0 ;;
  rmi)
    case "$2" in
      sha256:[0-9a-f]*) case "$2" in *" "*) ;; *) echo "$2" >> "$D/rmi.log"; echo x >> "$D/deleted"; exit 0 ;; esac ;;
    esac
    echo "bad-id:[$2]" >> "$D/rmi.rejected"; exit 1 ;;
esac
exit 0
]=])
-- fake df: FAKE_DF is a space-separated list of percentages; the Nth entry is
-- reported after N-1 deletions (the last repeats).
fs.write(d.rel .. "/bin/df", [=[#!/usr/bin/env bash
n=0; [ -f "$FAKE_DIR/deleted" ] && n=$(wc -l < "$FAKE_DIR/deleted")
set -- $FAKE_DF; i=0; pct=""
for p in "$@"; do pct="$p"; [ "$i" -ge "$n" ] && break; i=$((i+1)); done
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
echo "/dev/fake 100 $pct 0 ${pct}% /"
]=])
fs.write(d.rel .. "/bin/mountpoint", "#!/usr/bin/env bash\nexit 1\n")
T:must{ "chmod", "+x", d.abs .. "/bin/podman", d.abs .. "/bin/df", d.abs .. "/bin/mountpoint" }

local function lines_of(rel)
    local ok, s = pcall(fs.read, rel)
    local t = {}
    if ok and s then for l in s:gmatch("[^\n]+") do t[#t + 1] = l end end
    return t
end
local function run(df_list)
    for _, f in ipairs({ "rmi.log", "rmi.rejected", "deleted" }) do T:run{ "rm", "-f", d.abs .. "/" .. f } end
    local r = T:run{ SH, "-s", stdin = 'exec bash "$SUBJECT"\n', timeout_ms = 60000, env = {
        PATH = d.abs .. "/bin:" .. (env.get("PATH") or "/usr/bin:/bin"),
        HOME = env.get("HOME") or d.abs,
        SUBJECT = SUBJECT, FAKE_DIR = d.abs, FAKE_DF = df_list,
        PODMAN_STORAGE = d.abs .. "/storage",
    } }
    return r.code, (r.stdout or "") .. (r.stderr or ""), lines_of(d.rel .. "/rmi.log"), lines_of(d.rel .. "/rmi.rejected")
end
local function brief(o) return (o:gsub("\n", " | ")):sub(1, 400) end

-- 1
local rc, o, rmi, bad = run("95")
T:arm("1 ALL every old tillandsias image is evicted, oldest first, with bare ids, rc 0",
    rc == 0 and #bad == 0 and table.concat(rmi, ",") == "sha256:a1a1a1a1a1a1,sha256:b2b2b2b2b2b2,sha256:c3c3c3c3c3c3"
        and o:find("deleted 3 images", 1, true) ~= nil,
    "rc=" .. rc .. " rmi=[" .. table.concat(rmi, ",") .. "] rejected=[" .. table.concat(bad, ",") .. "] out: " .. brief(o))

-- 2
rc, o, rmi, bad = run("95 50")
T:arm("2 STOP eviction stops once df reports under threshold",
    rc == 0 and #bad == 0 and table.concat(rmi, ",") == "sha256:a1a1a1a1a1a1" and o:find("below threshold", 1, true) ~= nil,
    "rc=" .. rc .. " rmi=[" .. table.concat(rmi, ",") .. "] rejected=[" .. table.concat(bad, ",") .. "] out: " .. brief(o))

-- 3
rc, o, rmi, bad = run("40")
T:arm("3 UNDER no eviction under threshold, rc 0", rc == 0 and #rmi == 0 and #bad == 0,
    "rc=" .. rc .. " rmi=[" .. table.concat(rmi, ",") .. "] out: " .. brief(o))
T:finish()
