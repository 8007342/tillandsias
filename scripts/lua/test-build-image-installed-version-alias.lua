#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:747-knbp, order:2031-zq68, order:2268-kvxh
--
-- test-build-image-installed-version-alias.lua — an image rebuild must not orphan the tag the
-- INSTALLED binary launches by. Ported from scripts/test-build-image-installed-version-alias.sh;
-- same three arms, same lines, plus a final verdict line.
--
-- The launcher resolves images as `localhost/tillandsias-<img>:v<version>` where <version> is the
-- RUNNING (installed) binary's, while scripts/build-image.sh tags from the checkout's VERSION and
-- reaps every tillandsias-<img> tag outside its kept set. With an installed tray older than the
-- checkout, the rebuild deleted the launch tag and every forge launch was dead on arrival.
--
-- This drives the REAL scripts/build-image.sh against a fake podman (an image store that is a
-- file of tag lines) and a fake installed binary inside a scratch HOME, taking the "sources
-- unchanged" shortcut so no image is built. Each arm runs under `env -i` (an empty environment,
-- as the .sh did), because the kit's env= adds to the inherited one.
--   1 SKEW           installed v differs from VERSION: the installed tag exists afterwards, the
--                    rebuild says so, and the usability check ran through the Lua door (2031-zq68)
--   2 SKEW/PRE-EXIST the installed tag already present is not reaped (the 2026-08-15 failure)
--   3 NEGATIVE       installed v == VERSION: no extra tag, and no warning
--
-- Usage: tillandsias-plan script run scripts/lua/test-build-image-installed-version-alias.lua
-- Verdict: ok:build-image-installed-version-alias:3 arms | fail:build-image-installed-version-alias:<arm>

local fixture = require "common.fixture"
local T = fixture.new("build-image-installed-version-alias")
local ROOT = fixture.repo_root()
local BASH = fixture.which("bash")
local VERSION = text.trim(fs.read("VERSION") or "")
local SKEW_VERSION = "0.1.200001.1"   -- deliberately older than any real VERSION
local IMG = "forge"

local function fail(msg, ...)
    for _, s in ipairs{ ... } do if s and s ~= "" then out.line(s) end end
    out.line("FAIL: " .. msg)
    T:cleanup()
    verdict.emit("fail:build-image-installed-version-alias:" .. msg:match("^[%w-]+"), 1)
end

-- 2031-zq68: a RUNNABLE plan binary, so build-image.sh's usability check runs through the Lua door
-- and not its no-plan-binary fallback.
local PLAN_BIN = fixture.plan_binary()
if PLAN_BIN and not fixture.is_abs(PLAN_BIN) then PLAN_BIN = ROOT .. "/" .. PLAN_BIN:gsub("^%./", "") end
if not PLAN_BIN or PLAN_BIN == "" then
    fail("no runnable tillandsias-plan for the Lua path (build it: cargo build --release -p tillandsias-plan)")
end

-- 2268-kvxh: hash-image-sources.sh hashes through git; where git is not in /usr/bin:/bin (MSYS),
-- add its directory to the arms' PATH, and only then.
local GIT_DIR_PATH = ""
if not fixture.which("git", "/usr/bin:/bin") then
    local g = fixture.which("git")
    if g then GIT_DIR_PATH = ":" .. g:gsub("/[^/]*$", "") end
end

local W = T:scratch("work")
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/bin/podman", [==[
#!/usr/bin/env bash
set -euo pipefail
# 2031-zq68: the store is named by a TILLANDSIAS_FIXTURE_ variable, which the
# Lua door passes to its children (the TILLANDSIAS_ layer); FAKE_PODMAN_STORE
# is ALSO set, undeclared, as the control: a child of the door must not see it.
STORE="$TILLANDSIAS_FIXTURE_PODMAN_STORE"
_norm() { echo "${1#localhost/}"; }
case "${1:-}" in
  --version) echo "podman version 0.0.0-fake"; exit 0 ;;
  images)
    while read -r t; do [[ -n "$t" ]] && echo "localhost/$t"; done < "$STORE"
    exit 0 ;;
  image)
    case "${2:-}" in
      exists) grep -qxF "$(_norm "$3")" "$STORE" && exit 0 || exit 1 ;;
      inspect)
        echo "inspect $3 fake-store-visible=${FAKE_PODMAN_STORE:+yes}" >> "$STORE.calls"
        echo 0; exit 0 ;;
    esac
    exit 0 ;;
  tag)
    grep -qxF "$(_norm "$2")" "$STORE" || { echo "no such image $2" >&2; exit 1; }
    grep -qxF "$(_norm "$3")" "$STORE" || _norm "$3" >> "$STORE"
    exit 0 ;;
  rmi)
    shift
    for a in "$@"; do
      [[ "$a" == -* ]] && continue
      grep -vxF "$(_norm "$a")" "$STORE" > "$STORE.tmp" || true
      mv "$STORE.tmp" "$STORE"
    done
    exit 0 ;;
esac
exit 0
]==])
T:must{ "chmod", "+x", W.abs .. "/bin/podman" }

-- A native Windows door cannot spawn the fake (an extensionless bash script); hand it the fake
-- through bash (2268-kvxh).
local DOOR = {}
-- 2690-3msj: build-image.sh stages the forge's tillandsias-plan (a real musl
-- cargo build) before its "sources unchanged" shortcut; this fixture is about
-- tags, so the stager is a stub (land run 274: no host cargo, arm red).
fs.write(W.rel .. "/bin/stage-plan-stub.sh", "#!/usr/bin/env bash\necho '[stub] forge tillandsias-plan staging skipped'\n")
if fixture.which("cygpath") then
    local function m(p) return text.trim(T:run{ "cygpath", "-m", p }.stdout or "") end
    DOOR = { "TILLANDSIAS_PODMAN=" .. m(BASH), "TILLANDSIAS_PODMAN_ARGS=" .. m(W.abs .. "/bin/podman") }
end

local HASH = text.trim(T:must{ BASH, ROOT .. "/scripts/hash-image-sources.sh", IMG, ROOT .. "/images/default", ROOT }.stdout or "")

local function lines_of(rel) return text.lines(fs.exists(rel) and fs.read(rel) or "") end
local function store_has(rel, tag)
    for _, l in ipairs(lines_of(rel)) do if l == tag then return true end end
    return false
end

-- run_arm(arm, installed_version, seeded tags...) -> store rel path, build output text
local function run_arm(arm, installed, ...)
    local home = W.rel .. "/" .. arm
    local home_abs = W.abs .. "/" .. arm
    fs.mkdir(home .. "/.local/bin")
    fs.mkdir(home .. "/.cache/tillandsias/build-hashes")
    fs.write(home .. "/.local/bin/tillandsias", "#!/usr/bin/env bash\necho \"Tillandsias v" .. installed .. "\"\n")
    T:must{ "chmod", "+x", home_abs .. "/.local/bin/tillandsias" }
    -- Seed the content-hash tag so the "sources unchanged" shortcut applies.
    local seed = { "tillandsias-" .. IMG .. ":" .. HASH }
    for _, t in ipairs{ ... } do seed[#seed + 1] = t end
    fs.write(home .. "/store", table.concat(seed, "\n") .. "\n")
    fs.write(home .. "/.cache/tillandsias/build-hashes/.last-build-" .. IMG .. ".sha256", HASH .. "\n")
    local argv = { "/usr/bin/env", "-i",
        "HOME=" .. home_abs,
        "PATH=" .. W.abs .. "/bin:/usr/bin:/bin" .. GIT_DIR_PATH,
        "TILLANDSIAS_FIXTURE_PODMAN_STORE=" .. home_abs .. "/store",
        "FAKE_PODMAN_STORE=" .. home_abs .. "/store" }
    for _, d in ipairs(DOOR) do argv[#argv + 1] = d end
    for _, a in ipairs{ "TILLANDSIAS_PLAN_BIN=" .. PLAN_BIN, "TILLANDSIAS_FORGE_PLAN_STAGER=" .. W.abs .. "/bin/stage-plan-stub.sh", "TERM=dumb", BASH, ROOT .. "/scripts/build-image.sh", IMG } do
        argv[#argv + 1] = a
    end
    argv.cwd = ROOT
    argv.timeout_ms = 300000
    local r = T:run(argv)
    local o = (r.stdout or "") .. (r.stderr or "")
    fs.write(home .. "/out", o)
    if r.code ~= 0 then fail(arm .. ": build-image.sh exited nonzero", o) end
    return home .. "/store", o
end

-- arm 1: skew, installed tag absent before the rebuild
local store, o = run_arm("skew", SKEW_VERSION)
local want = "tillandsias-" .. IMG .. ":v" .. SKEW_VERSION
if not store_has(store, want) then
    fail("skew: the installed binary's tag v" .. SKEW_VERSION .. " is not in the store after the rebuild — the launch path is orphaned", o)
end
if not o:lower():find("version skew", 1, true) then
    fail("skew: the rebuild aliased the installed tag without saying so")
end
-- 2031-zq68: only the Lua door's child cannot see the undeclared FAKE_PODMAN_STORE.
local door_inspect = false
for _, l in ipairs(lines_of(store .. ".calls")) do
    if l:match("^inspect [^ ]+ fake%-store%-visible=$") then door_inspect = true end
end
if not door_inspect then
    fail("skew: verify-image-usable.lua did not run through the Lua door (no inspect without FAKE_PODMAN_STORE)",
        o, fs.exists(store .. ".calls") and fs.read(store .. ".calls") or "")
end

-- arm 2: skew, installed tag ALREADY present (the 2026-08-15 failure)
store, o = run_arm("skew-preexisting", SKEW_VERSION, want)
if not store_has(store, want) then
    fail("skew-preexisting: the rebuild REAPED the tag the installed binary launches by", o)
end

-- arm 3: negative control — no skew, nothing extra, nothing said
store, o = run_arm("noskew", VERSION)
local extra = {}
for _, l in ipairs(lines_of(store)) do
    local plain = function(s) return (s:gsub("%p", "%%%0")) end
    if not (l:find(":v" .. plain(VERSION) .. "$") or l:find(":latest$") or l:find(":" .. ("%x"):rep(16) .. "%x*$")) then
        extra[#extra + 1] = l
    end
end
if #extra > 0 then fail("negative control: rebuild added unexpected tags: " .. table.concat(extra, "\n")) end
if o:lower():find("version skew", 1, true) then
    fail("negative control: installed binary and VERSION agree, but the rebuild warned about skew")
end

out.line("ok: build-image.sh keeps the installed binary's launch tag resolvable under version skew (747-knbp)")
T:cleanup()
verdict.emit("ok:build-image-installed-version-alias:3 arms", 0)
