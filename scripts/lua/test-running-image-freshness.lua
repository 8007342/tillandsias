#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:git-mirror-service, spec:user-runtime-lifecycle, spec:litmus-framework, order:422, order:2272-cuxh, order:2607-9ffc
-- @env PATH HOME XDG_RUNTIME_DIR
-- preflight: gate-only — it builds two images and runs a container (32 s on lenovinha 2026-11-24)
--
-- test-running-image-freshness.lua — fixture for
-- scripts/lua/check-running-image-freshness.lua (order 422; ported by 2669-gp3e). Port of
-- scripts/test-running-image-freshness.sh (shell-to-lua debt); the same six cases.
--
-- The gate exists to stop us debugging a defect we already fixed because the
-- RUNNING container still serves a pre-fix image (301->302, 369->384,
-- 414->422). A freshness gate that cannot DETECT staleness is worse than none,
-- so case 3, the negative control, is load-bearing: a genuinely distinct image
-- under the tillandsias-git repo, carrying a canonical 64-hex source-hash tag
-- that is not the expected one, runs in a container and the gate must FAIL.
--
--   1 usage errors (unknown flag, unknown image) exit 2
--   2 no running container exits 0; --require-running exits 1
--   3 NC a stale running image exits 1 and names STALE and the container
--   4 the current image passes — only where :latest IS this checkout's image
--     (2272-cuxh); otherwise said, not run
--   5 a label-only identity is INDETERMINATE, never STALE
--   6 --strict escalates indeterminate to exit 3
--
-- The source-digest label is set by the fixture's Containerfile, not inherited:
-- only the Rust image_builder writes it, and build-image.sh does not (2272-cuxh).
-- Hermetic: a dedicated container name and two dedicated tags, removed on every
-- exit path (finish, skip, refuse) through the wrapped T:cleanup.
--
-- GRAMMAR ok:running-image-freshness:<n> arms | violation:running-image-freshness:<n>-failed | skip:running-image-freshness:<why>

local fixture = require "common.fixture"
local T = fixture.new("running-image-freshness")
local ROOT = fixture.repo_root()
-- 2669-gp3e: the gate is Lua, run on the one runner; `--` hands it its arguments.
local PLAN = fixture.plan_binary()
local GATE = "scripts/lua/check-running-image-freshness.lua"
local C_NAME = "tillandsias-git-freshness-fixture"
local STALE_HASH = "00000000000000000000000000000000000000000000000000000000deadbeef"
local STALE_TAG = "localhost/tillandsias-git:" .. STALE_HASH
local UNIDENTIFIED_TAG = "localhost/tillandsias-git:v0.0.0-freshness-fixture"
local LATEST = "localhost/tillandsias-git:latest"

-- `...` expands fully only as the LAST item of a table constructor; followed
-- by `timeout_ms = ...` it yields ONE value, so the argv is built first.
local function argv(timeout, head, ...)
    local a = { head, ... }
    a.timeout_ms = timeout
    return a
end
local function pod(...) return T:run(argv(300000, "podman", ...)) end
local function quiet_rm() pod("rm", "-f", C_NAME) end
local base_cleanup = T.cleanup
local podman_ok = false
function T:cleanup()
    if podman_ok then
        quiet_rm()
        pod("rmi", "-f", STALE_TAG)
        pod("rmi", "-f", UNIDENTIFIED_TAG)
    end
    base_cleanup(self)
end
-- A setup step that fails is a failed arm and ends the run (the .sh's `fail`).
local function setup(ok, what)
    if ok then return end
    T:arm("setup: " .. what, false, "setup failed")
    T:finish()
end
local function gate(...)
    local r = T:run(argv(120000, PLAN, "script", "run", GATE, "--", ...))
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function inspect(fmt, ref)
    local r = pod("inspect", "-f", fmt, ref)
    return r.code == 0 and text.trim(r.stdout or "") or ""
end

if PLAN == "" then T:refuse("no-plan-binary", "the gate is Lua and needs tillandsias-plan script run") end
if fixture.which("podman") == nil then T:skip("no-podman (named skip, not a pass)") end
podman_ok = true
if pod("image", "exists", LATEST).code ~= 0 then
    T:skip("no-git-image — scripts/build-image.sh git builds it (named skip, not a pass)")
end
-- A leaked container from a previous run must not satisfy the negative control.
quiet_rm()
local d = T:scratch()

-- 1
local rc1 = gate("--bogus-flag")
local rc1b = gate("nosuchimagename")
T:arm("1 usage errors exit 2", rc1 == 2 and rc1b == 2, "unknown flag rc=" .. rc1 .. ", unknown image rc=" .. rc1b)

-- 2
local rc2 = gate("--name", C_NAME, "git")
local rc2b = gate("--require-running", "--name", C_NAME, "git")
T:arm("2 an absent container exits 0, --require-running exits 1", rc2 == 0 and rc2b == 1,
    "plain rc=" .. rc2 .. ", --require-running rc=" .. rc2b)

-- 3 NEGATIVE CONTROL. LABEL, not RUN: the derived image runs as non-root and
-- needs no write access.
local function containerfile(kind)
    fs.write(d.rel .. "/Containerfile", "FROM " .. LATEST .. "\nLABEL tillandsias.freshness.fixture=\"" .. kind
        .. "\" io.tillandsias.image.source-digest=\"sha256:" .. STALE_HASH .. "\"\n")
end
local DIGEST_FMT = '{{index .Labels "io.tillandsias.image.source-digest"}}'
local function has_digest(ref) local v = inspect(DIGEST_FMT, ref); return v ~= "" and v ~= "<no value>" end
containerfile("stale")
setup(pod("build", "-q", "-t", STALE_TAG, d.abs).code == 0, "case 3: could not build the synthetic stale image")
local stale_id, current_id = inspect("{{.Id}}", STALE_TAG), inspect("{{.Id}}", LATEST)
setup(stale_id ~= "" and stale_id ~= current_id, "case 3: the synthetic image is not distinct from the current image")
setup(has_digest(STALE_TAG), "case 3: the synthetic stale image carries no source-digest label")
setup(pod("run", "-d", "--name", C_NAME, "--entrypoint", "sleep", STALE_TAG, "300").code == 0,
    "case 3: could not start a container from the synthetic stale image")
local running = "\n" .. (pod("ps", "--format", "{{.Names}}").stdout or "") .. "\n"
setup(running:find("\n" .. C_NAME .. "\n", 1, true) ~= nil, "case 3: the synthetic stale container is not running")
local rc3, o3 = gate("--name", C_NAME, "git")
T:arm("3 NC a stale running image is DETECTED and named",
    rc3 == 1 and o3:find("STALE", 1, true) ~= nil and o3:find(C_NAME, 1, true) ~= nil,
    "rc=" .. rc3 .. " output: " .. o3:gsub("\n", " "):sub(1, 300))

-- 4 only where :latest is this checkout's image (2272-cuxh)
local h = T:run{ ROOT .. "/scripts/hash-image-sources.sh", "git", ROOT .. "/images/git", ROOT, timeout_ms = 60000 }
local expected = text.trim(h.stdout or "")
setup(h.code == 0 and expected ~= "", "case 4: cannot hash images/git")
local tags = " " .. inspect("{{range .RepoTags}}{{.}} {{end}}", LATEST) .. " "
if not tags:find(" localhost/tillandsias-git:" .. expected .. " ", 1, true) then
    out.line("not-run:running-image-freshness:case4 — :latest is not this checkout's image ("
        .. expected:sub(1, 12) .. "); scripts/build-image.sh git builds it")
else
    quiet_rm()
    setup(pod("run", "-d", "--name", C_NAME, "--entrypoint", "sleep", LATEST, "300").code == 0,
        "case 4: could not start a container from the current image")
    local rc4, o4 = gate("--name", C_NAME, "git")
    T:arm("4 the current running image passes and says so",
        rc4 == 0 and o4:find("ok: " .. C_NAME .. " runs current", 1, true) ~= nil,
        "rc=" .. rc4 .. " output: " .. o4:gsub("\n", " "):sub(1, 300))
end

-- 5 a tag absence is not stale content: the label alone is INDETERMINATE
quiet_rm()
containerfile("unidentified")
setup(pod("build", "-q", "-t", UNIDENTIFIED_TAG, d.abs).code == 0, "case 5: could not build the unidentified image")
local utags = inspect("{{range .RepoTags}}{{.}} {{end}}", UNIDENTIFIED_TAG)
setup(not utags:find("tillandsias%-git:" .. string.rep("[0-9a-f]", 64)), "case 5: the unidentified image carries a canonical hash tag")
setup(has_digest(UNIDENTIFIED_TAG), "case 5: the unidentified image carries no source-digest label")
setup(pod("run", "-d", "--name", C_NAME, "--entrypoint", "sleep", UNIDENTIFIED_TAG, "300").code == 0,
    "case 5: could not start the unidentified container")
local rc5, o5 = gate("--name", C_NAME, "git")
T:arm("5 an unidentifiable image is INDETERMINATE, never STALE",
    rc5 == 0 and o5:lower():find("indeterminate", 1, true) ~= nil and not o5:find("STALE", 1, true),
    "rc=" .. rc5 .. " output: " .. o5:gsub("\n", " "):sub(1, 300))

-- 6
local rc6 = gate("--strict", "--name", C_NAME, "git")
T:arm("6 --strict escalates indeterminate to exit 3", rc6 == 3, "rc=" .. rc6)
T:finish()
