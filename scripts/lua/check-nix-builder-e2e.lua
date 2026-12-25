#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR HOSTNAME TILLANDSIAS_NIX_CHROOT_STORE TILLANDSIAS_NIX_CACHE_SCRIPT TILLANDSIAS_NIX_BUILDER_IMAGE TILLANDSIAS_CA_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2805-6etw, order:790-6n2k, order:799-tb7q
--
-- check-nix-builder-e2e.lua — does the nix container build lane work end to end?
-- Ported from scripts/check-nix-builder-e2e.sh (2805-6etw), which is retired.
--
-- The ladder, each rung a verdict the .sh printed:
--   1. nix is usable here, ASKED of scripts/nix-toolbox.sh capability (799-tb7q:
--      never a PATH lookup of the nix binary; a host whose nix lives in the toolbox must not
--      skip green)                                   else ok:nix-e2e:skip:no-nix
--   2. the nix cache service reports "running"       else ok:nix-e2e:skip:cache-unreachable
--   3. --dry-run stops here                          ok:nix-e2e:dry-run:prereqs-met
--   4. the builder image exists, or builds from images/builder/Containerfile
--                                                    else blocked:nix-e2e:image-failed
--   5. nix build .#tillandsias-x86_64-musl inside the builder container, against
--      the chroot store, with the cache's substituter args (its CA bundle
--      mounted at a fixed path; without a bundle, no substituter: a cold build)
--                                                    else blocked:nix-e2e:build-failed:wall=<s>s
--   6. wall time within 3x the expected 96 s         else blocked:nix-e2e:timeout:wall=...
--   7. one metrics line in .cache/metrics/nix-e2e-<date>.jsonl, then
--      ok:nix-e2e:wall=<s>s:substituted=<n>:built=<n>:total=<n>
-- Exit 0 on ok, 1 on blocked.

local cp = require "common.proc"

local function run(argv, ms) return cp.run{ argv = argv, timeout_ms = ms or 60000 } end

local top = run({ "git", "rev-parse", "--show-toplevel" })
local ROOT = text.trim(top.stdout or "")
if top.outcome ~= "ran" or ROOT == "" then
    verdict.emit("blocked:nix-e2e:no-repo-root", 1, "  error: git rev-parse --show-toplevel: " .. tostring(top.why))
end

local HOME = env.get("HOME") or ""
local CHROOT_STORE = env.get("TILLANDSIAS_NIX_CHROOT_STORE") or (HOME .. "/.local/share/tillandsias/nix-store")
local CACHE = env.get("TILLANDSIAS_NIX_CACHE_SCRIPT") or (ROOT .. "/scripts/nix-cache-service.sh")
local IMAGE = env.get("TILLANDSIAS_NIX_BUILDER_IMAGE") or "tillandsias-nix-builder"

-- TILLANDSIAS_CA_DIR, else the first line of images/default/ca-path.txt with
-- ${HOME} expanded, plus /ca (what scripts/lib-ca-path.sh computes)
local CA_DIR = env.get("TILLANDSIAS_CA_DIR") or ""
if CA_DIR == "" then
    local m = fs.read("images/default/ca-path.txt")
    if not m then verdict.emit("blocked:ca-path:manifest-unreadable:" .. ROOT .. "/images/default/ca-path.txt", 1) end
    for l in (m .. "\n"):gmatch("([^\n]*)\n") do
        local t = l:gsub("%s", "")
        if t ~= "" and t:sub(1, 1) ~= "#" then CA_DIR = t:gsub("%${HOME}", function() return HOME end) .. "/ca"; break end
    end
end

local DRY_RUN = (arg and arg[1]) == "--dry-run"
local EXPECTED_WALL, TOLERANCE = 96, 3

-- 1. nix
-- native-argv: nix-toolbox.sh is a bash tool; the nix lane runs on Linux and macOS hosts only
if run({ "bash", ROOT .. "/scripts/nix-toolbox.sh", "capability" }, 120000).outcome ~= "ran" then
    verdict.emit("ok:nix-e2e:skip:no-nix", 0)
end

-- 2. the cache service. A cache script that is not executable is unreachable,
-- as in the .sh ([[ -x ]]); it is run directly, by its own interpreter line.
local function cache(sub)
    if not fs.exists(CACHE) then return nil end
    local r = run({ CACHE, sub }, 60000)
    if r.outcome ~= "ran" then return nil end
    return r.stdout or ""
end
local status = cache("status")
if not status or not status:find("running", 1, true) then
    verdict.emit("ok:nix-e2e:skip:cache-unreachable", 0)
end

-- 3.
if DRY_RUN then verdict.emit("ok:nix-e2e:dry-run:prereqs-met", 0) end

-- 4. the builder image
if run({ "podman", "image", "exists", IMAGE }).outcome ~= "ran" then
    local cf = ROOT .. "/images/builder/Containerfile"
    if not fs.exists("images/builder/Containerfile") then
        verdict.emit("blocked:nix-e2e:image-failed", 1, "[nix-e2e] Containerfile not found at " .. cf)
    end
    log.raw("[nix-e2e] Building builder image...")
    local b = run({ "podman", "build", "--http-proxy=false", "-t", IMAGE, "-f", cf, ROOT .. "/images/builder" }, 3600000)
    for _, l in ipairs(text.lines((b.stdout or "") .. (b.stderr or ""))) do log.raw("  [build] " .. l) end
    if b.outcome ~= "ran" then verdict.emit("blocked:nix-e2e:image-failed", 1) end
end

-- 5. substituter args from the cache; its CA bundle is mounted at a fixed path
local MOUNT = "/run/tillandsias/ca-bundle.crt"
local sub = {}
for _, l in ipairs(text.lines(cache("substituter-args") or "")) do if l ~= "" then sub[#sub + 1] = l end end
local bundle = ""
if #sub > 0 then
    for i = 1, #sub - 1 do if sub[i] == "--ssl-cert-file" then bundle = sub[i + 1]; break end end
    local readable = bundle ~= "" and run({ "test", "-s", bundle }).outcome == "ran"
    if readable then
        for i = 1, #sub - 1 do if sub[i] == "--ssl-cert-file" then sub[i + 1] = MOUNT end end
    else
        log.raw("[nix-e2e] cache CA bundle missing on host (" .. (bundle ~= "" and bundle or "none") .. "); building without the substituter")
        sub, bundle = {}, ""
    end
end
if bundle == "" then
    for _, c in ipairs({ "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/cert.pem" }) do
        if run({ "test", "-r", c }).outcome == "ran" then bundle = c; break end
    end
end

-- The in-container command is one shell string, as in the .sh; each substituter
-- argument is single-quoted, so a path with a space stays one word.
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local nix = "nix --extra-experimental-features 'nix-command flakes' --store /host-store"
for _, a in ipairs(sub) do nix = nix .. " " .. q(a) end

log.raw("[nix-e2e] Running nix build inside builder container...")
local argv = { "podman", "run", "--rm", "--privileged", "--network", "host", "--http-proxy=false",
    "--security-opt", "label=disable", "-v", CHROOT_STORE .. ":/host-store", "-v", ROOT .. ":/work" }
if CA_DIR ~= "" and run({ "test", "-d", CA_DIR }).outcome == "ran" then
    argv[#argv + 1] = "-v"; argv[#argv + 1] = CA_DIR .. ":" .. CA_DIR .. ":ro"
end
if bundle ~= "" then argv[#argv + 1] = "-v"; argv[#argv + 1] = bundle .. ":" .. MOUNT .. ":ro" end
for _, a in ipairs({ "-e", "container=podman", IMAGE, "-c",
    "cd /work && " .. nix .. " build .#tillandsias-x86_64-musl --print-build-logs 2>&1" }) do argv[#argv + 1] = a end

local t0 = time.now_ms()
local b = run(argv, 3600000)
local elapsed = (time.now_ms() - t0) // 1000
local out = (b.stdout or "") .. (b.stderr or "")
local lines = text.lines(out)
local function tail(n) local t = {}; for i = math.max(1, #lines - n + 1), #lines do t[#t + 1] = lines[i] end; return table.concat(t, "\n") end
if b.outcome ~= "ran" then
    verdict.emit("blocked:nix-e2e:build-failed:wall=" .. elapsed .. "s", 1, tail(20))
end

local substituted, built = 0, 0
for _, l in ipairs(lines) do
    if l:find("^copying.*paths from the binary cache") then substituted = substituted + 1 end
    if l:find("^building") then built = built + 1 end
end
local total = substituted + built

-- 6.
local max = EXPECTED_WALL * TOLERANCE
if elapsed > max then
    verdict.emit("blocked:nix-e2e:timeout:wall=" .. elapsed .. "s:expected=" .. EXPECTED_WALL .. "s:max=" .. max .. "s", 1, tail(5))
end

-- 7. one metrics line per run, appended
local iso = time.iso_utc()
local day = iso:sub(1, 10):gsub("-", "")
local host = env.get("HOSTNAME") or text.trim(run({ "hostname" }).stdout or "")
fs.mkdir(".cache/metrics")
local mf = ".cache/metrics/nix-e2e-" .. day .. ".jsonl"
fs.write(mf, (fs.read(mf) or "") .. ('{"ts":"%s","wall_s":%d,"substituted":%d,"built":%d,"total":%d,"host":"%s"}\n')
    :format(iso, elapsed, substituted, built, total, host))

verdict.emit(("ok:nix-e2e:wall=%ds:substituted=%d:built=%d:total=%d"):format(elapsed, substituted, built, total), 0)
