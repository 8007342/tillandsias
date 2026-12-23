#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1134-u934, order:1140-i6ct, order:2207-v7x2, order:2859-vktr, spec:tillandsias-vault
-- @env TILLANDSIAS_LIVE_VAULT_FIXTURE TILLANDSIAS_VAULT_CONTAINER TILLANDSIAS_VAULT_STOP_GRACE TILLANDSIAS_VAULT_ENTRYPOINT
--
-- test-vault-shutdown-forwards-sigterm.lua — the closure 1134-u934 named, ported
-- from scripts/test-vault-shutdown-forwards-sigterm.sh (2859-vktr).
--
-- WHAT IT ASSERTS, against a LIVE container rather than the script's text:
-- `podman stop -t <grace> <container>` returns in well under the grace AND the
-- container's ExitCode is 0. Elapsed alone would pass a container that exits
-- fast for a bad reason; ExitCode alone would pass one that burned the grace.
-- The defect (a PID-1 shell trapping nothing, `$!` holding tee's pid) is a
-- property of the process tree at runtime, so a text check would have passed
-- the wrong fix (a trap forwarding to tee).
--
-- WHICH ENTRYPOINT DID WE MEASURE (1140-i6ct). A fixture that measures a
-- DEPLOYED image while living in the tree that defines it disagrees with its
-- own tree until the host rebuilds (yoga 2026-09-13: a FAIL with the fix in the
-- tree, from an image built 23 h before it). So a red is attributed first: the
-- entrypoint the container runs, hashed, against images/vault/entrypoint.sh
-- here. match -> the tree is indicted; differs -> stale image (rc 4);
-- unknown -> cannot attribute (rc 3). The measurement is ALWAYS taken; the
-- verdict is common.vault_shutdown's, and test-vault-shutdown-fixture-classifier.lua
-- pins it, including the negative control that keeps a red reachable.
--
-- OPT-IN ONLY (2207-v7x2). This stops a REAL container, by default the host's
-- live tillandsias-vault; a land gate's changed-fixture pass ran it on yoga
-- 2026-11-21 and left the vault stopped. Without TILLANDSIAS_LIVE_VAULT_FIXTURE=1
-- it prints a named skip and exits 3 before touching podman, and the
-- `-- @live-fixture` marker below makes preflight-fixtures-default-target.sh
-- skip it by name. test-live-vault-fixture-is-opt-in.lua pins both. A container
-- that was running is started again after the measurement.
--
-- USAGE   TILLANDSIAS_LIVE_VAULT_FIXTURE=1 tillandsias-plan script run scripts/lua/test-vault-shutdown-forwards-sigterm.lua
-- EXIT    0 green | 1 FAIL (1134-u934) | 3 could not run / cannot attribute | 4 stale image

local vs = require "common.vault_shutdown"

-- The marker preflight-fixtures-default-target.sh skips by name (2207-v7x2). It
-- sits below the header: the runner refuses an @ directive it does not know there.
-- @live-fixture TILLANDSIAS_LIVE_VAULT_FIXTURE

local function get(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

if get("TILLANDSIAS_LIVE_VAULT_FIXTURE") ~= "1" then
    verdict.emit("skip:vault-shutdown:live-fixture-not-opted-in — set TILLANDSIAS_LIVE_VAULT_FIXTURE=1 to stop and restart "
        .. (get("TILLANDSIAS_VAULT_CONTAINER") or "tillandsias-vault") .. " for the measurement (2207-v7x2)", 3)
end

local CONTAINER = get("TILLANDSIAS_VAULT_CONTAINER") or "tillandsias-vault"
local GRACE = tonumber(get("TILLANDSIAS_VAULT_STOP_GRACE") or "30") or 30
local TREE_ENTRYPOINT = get("TILLANDSIAS_VAULT_ENTRYPOINT") or "images/vault/entrypoint.sh"
-- Half the grace: comfortably under it for a forwarded SIGTERM, comfortably
-- over the few seconds a vault takes to seal and exit.
local BUDGET = GRACE // 2

local function podman(args, timeout_ms)
    local argv = { "podman" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, timeout_ms = timeout_ms or 60000 }
    return r.code, text.trim(r.stdout or ""), r
end
local function inspect(fmt)
    local _, o = podman({ "inspect", CONTAINER, "--format", fmt })
    return o
end

local probe = proc.run{ argv = { "podman", "--version" }, timeout_ms = 30000 }
if probe.code ~= 0 then verdict.emit("could-not-run:no-podman (1134-u934)", 3) end
if podman({ "container", "exists", CONTAINER }) ~= 0 then
    verdict.emit("could-not-run:no-vault-container:" .. CONTAINER .. " (1134-u934) — run `tillandsias --init` first", 3)
end

local was_running = inspect("{{.State.Running}}") == "true"
if not was_running then
    out.line("test: " .. CONTAINER .. " is not running — starting it for the measurement")
    if podman({ "start", CONTAINER }) ~= 0 then verdict.emit("could-not-run:vault-would-not-start (1134-u934)", 3) end
end

-- Healthy before measuring: a stop during init measures init, not shutdown.
local i = 0
while inspect("{{.State.Health.Status}}") ~= "healthy" do
    i = i + 1
    if i > 60 then
        if not was_running then podman({ "stop", "-t", "5", CONTAINER }) end
        verdict.emit("could-not-run:vault-never-became-healthy-in-60s (1134-u934)", 3)
    end
    proc.run{ argv = { "sleep", "1" }, timeout_ms = 5000 }
end

-- The entrypoint verdict. Bytes, not a tar stream: `podman cp … -` hashes
-- mtimes. podman cp to a file first; podman exec cat as the fallback.
local function sha_file(path)
    local r = proc.run{ argv = { "sha256sum", path }, timeout_ms = 30000 }
    if r.code ~= 0 then return "" end
    return (r.stdout or ""):match("^(%x+)") or ""
end
local function sha_bytes(b)
    local r = proc.run{ argv = { "sha256sum" }, stdin = b, timeout_ms = 30000 }
    if r.code ~= 0 then return "" end
    return (r.stdout or ""):match("^(%x+)") or ""
end
local tree_hash = fs.exists(TREE_ENTRYPOINT) and sha_file(TREE_ENTRYPOINT) or ""
local image_hash = ""
local mk = proc.run{ argv = { "mktemp", "-d" }, timeout_ms = 10000 }
local cp_dir = text.trim(mk.stdout or "")
if mk.code == 0 and cp_dir ~= "" then
    local dest = cp_dir .. "/entrypoint.sh"
    if podman({ "cp", CONTAINER .. ":/usr/local/bin/tillandsias-vault-entrypoint.sh", dest }) == 0 then
        local s = proc.run{ argv = { "test", "-s", dest }, timeout_ms = 5000 }
        if s.code == 0 then image_hash = sha_file(dest) end
    end
    proc.run{ argv = { "rm", "-rf", cp_dir }, timeout_ms = 15000 }
end
if image_hash == "" then
    -- The .sh hashed this pipeline's output whatever cat's status; an empty
    -- read hashes to the empty sha, which is rejected below.
    local _, _, r = podman({ "exec", CONTAINER, "cat", "/usr/local/bin/tillandsias-vault-entrypoint.sh" })
    image_hash = sha_bytes(r.stdout or "")
end
local EMPTY_SHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
local entrypoint = "unknown"
if tree_hash ~= "" and image_hash ~= "" and image_hash ~= EMPTY_SHA then
    entrypoint = (tree_hash == image_hash) and "match" or "differs"
end
out.line("entrypoint: container=" .. image_hash:sub(1, 12) .. " tree=" .. tree_hash:sub(1, 12) .. " -> " .. entrypoint)

out.line("test: stopping " .. CONTAINER .. " with -t " .. GRACE .. " (budget: under " .. BUDGET .. "s, exit 0)")
local t0 = time.now_ms()
podman({ "stop", "-t", tostring(GRACE), CONTAINER }, (GRACE + 60) * 1000)
local elapsed = (time.now_ms() - t0) // 1000
local exit_code = inspect("{{.State.ExitCode}}")
local oom = inspect("{{.State.OOMKilled}}")
out.line("measured: elapsed=" .. elapsed .. "s exit_code=" .. exit_code .. " oom_killed=" .. oom .. " grace=" .. GRACE .. "s")

if was_running and podman({ "start", CONTAINER }) ~= 0 then
    out.line("warn: could not restart " .. CONTAINER .. " after the measurement")
end

local rc, lines = vs.classify(tostring(elapsed), tostring(BUDGET), exit_code ~= "" and exit_code or "unreadable", entrypoint)
for k = 1, #lines - 1 do out.line(lines[k]) end
verdict.emit(lines[#lines], rc)
