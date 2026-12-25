#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:1324-ujvb, order:2890-myhr
-- @env HOME TILLANDSIAS_COSIGN_CACHE TILLANDSIAS_BUILDER_TOOLBOX
-- @env-profile net-egress toolbox
--
-- ensure-cosign.lua — put a VERIFIED cosign in the user's cache, idempotently.
-- Ported from ensure-cosign.sh. It verifies and never signs: signing stays in
-- the cloud release (operator, 2026-09-22).
--
-- Usage: tillandsias-plan script run scripts/lua/ensure-cosign.lua
--
-- WHO VERIFIES COSIGN? Two checks, in this order, and neither replaces the other:
--   1. SHA256. The release manifest must match scripts/cosign-release.pin, and
--      the binary must match the manifest. Until then the binary is never made
--      executable and never run.
--   2. sigstore. That cosign then verifies the signatures of its own binary and
--      of the manifest, with the pin's identity and issuer. Check 1 fixed WHICH
--      bytes run; this asks whether sigstore published them, so whether the pin
--      itself is honest.
-- Only then is it installed.
--
-- COULD NOT RUN IS NOT FAILED. A host that cannot finish (no curl, no network,
-- no pinned build, a binary that does not execute here) exits 0 and says so.
-- `verification-failed` means a check RAN and said no. Running a Linux binary
-- on a Mac was once reported as a bad signature (1324-ujvb).
--
-- Output: one cosign: line, in the release smoke's vocabulary, then the runner's:
--   cosign:verified:1/1                   ok:ensure-cosign:verified                0
--   cosign:already-verified:1/1           ok:ensure-cosign:already-verified        0
--   cosign:could-not-run:<reason>         skip:ensure-cosign:<reason>              0
--   cosign:verification-failed:<check>    violation:ensure-cosign:<check>          1
-- The installed path is on stderr.

local PIN = "scripts/cosign-release.pin"
local TMP
local wrote = {} -- every file put in TMP

local function finish(line, result, code)
    if TMP then
        -- By name, never recursively: the cache is outside the workspace, where
        -- the runner refuses a recursive rm. rmdir refuses a directory that
        -- holds anything else.
        local rm = { "rm", "-f", "--" }
        for _, f in ipairs(wrote) do rm[#rm + 1] = f end
        if #wrote > 0 then proc.run{ argv = rm } end
        if not proc.run{ argv = { "rmdir", "--", TMP } }.ok then log.raw("[ensure-cosign] left behind: " .. TMP) end
    end
    out.line("cosign:" .. line)
    verdict.emit(result, code)
end
local function cannot(reason, ...)
    for _, l in ipairs{ ... } do log.raw("[ensure-cosign] " .. l) end
    finish("could-not-run:" .. reason, "skip:ensure-cosign:" .. reason, 0)
end
local function failed(check, ...)
    for _, l in ipairs{ ... } do log.raw("[ensure-cosign] " .. l) end
    finish("verification-failed:" .. check, "violation:ensure-cosign:" .. check, 1)
end

local function run(argv, timeout_s) return proc.run{ argv = argv, timeout_ms = (timeout_s or 60) * 1000 } end
local function setting(name, default)
    local v = env.get(name) or ""
    return v ~= "" and v or default
end

-- ---- the pin --------------------------------------------------------------
-- Keys are read at the start of a line: the pin's prose discusses them too.
if not fs.exists(PIN) then cannot("no-pin-file") end
local pin, assets = {}, {}
for _, l in ipairs(text.lines(fs.read(PIN))) do
    local platform, asset = l:match("^platform=([^=]*)=(.+)$")
    if platform then
        assets[platform] = assets[platform] or asset
    else
        local k, v = l:match("^([%w_]+)=(.+)$")
        if k then pin[k] = pin[k] or v end
    end
end
for _, k in ipairs{ "version", "checksums", "checksums_sha256", "certificate_identity", "certificate_oidc_issuer" } do
    if not pin[k] then cannot("pin-field-missing:" .. k) end
end

local function uname(flag) return text.trim(run{ "uname", flag }.stdout or ""):lower() end
local platform = uname("-s") .. "/" .. uname("-m")
local asset = assets[platform]
if not asset then
    cannot("unsupported-platform:" .. platform,
        "no pinned cosign build for " .. platform .. ". Nothing was downloaded, run or checked.",
        "If sigstore publishes one, add a platform=" .. platform .. "=<asset> line to " .. PIN .. ".")
end

-- ---- already here? --------------------------------------------------------
-- Ask the binary, never a marker file. Another version is replaced.
local cache = setting("TILLANDSIAS_COSIGN_CACHE", (env.get("HOME") or "") .. "/.cache/tillandsias/cosign")
local installed = cache .. "/cosign-" .. pin.version
local here = run{ installed, "version" }
if here.ok and (here.stdout or ""):find(pin.version, 1, true) then
    log.raw(installed)
    finish("already-verified:1/1", "ok:ensure-cosign:already-verified", 0)
end

-- ---- download -------------------------------------------------------------
if not run{ "curl", "--version" }.ok then cannot("no-curl") end
if not run{ "mkdir", "-p", "--", cache }.ok then cannot("cache-dir-unwritable") end
-- Inside the cache, so the final move is a rename on one filesystem.
local made = run{ "mktemp", "-d", cache .. "/.new.XXXXXX" }
if not made.ok then cannot("no-tmpdir") end
TMP = text.trim(made.stdout)

local BASE = "https://github.com/sigstore/cosign/releases/download/" .. pin.version .. "/"
local function fetch(name)
    for _, f in ipairs{ name, name .. ".sigstore.json" } do
        wrote[#wrote + 1] = TMP .. "/" .. f
        local r = run({ "curl", "--proto", "=https", "--tlsv1.2", "-sSfL", BASE .. f, "-o", TMP .. "/" .. f }, 1800)
        if not r.ok then cannot("download-failed:" .. name, text.trim(r.stderr or "")) end
    end
end
local function sha256(name)
    local r = run({ "sha256sum", "--", TMP .. "/" .. name }, 300)
    if r.status == "spawn_failed" then r = run({ "shasum", "-a", "256", "--", TMP .. "/" .. name }, 300) end
    if r.status == "spawn_failed" then cannot("no-sha256sum") end
    return (r.stdout or ""):match("^%x+") or ""
end

-- ---- check 1: sha256, before anything is executed --------------------------
fetch(pin.checksums)
local got = sha256(pin.checksums)
if got ~= pin.checksums_sha256 then
    failed("sha256", "SHA256 MISMATCH on " .. pin.checksums .. " against " .. PIN,
        "  expected: " .. pin.checksums_sha256, "  got:      " .. got,
        "Nothing was executed. Either the pin is stale (roll it forward deliberately,",
        "re-reading the certificate identity) or this is not the release it names.")
end
local want
for _, l in ipairs(text.lines(run{ "cat", "--", TMP .. "/" .. pin.checksums }.stdout or "")) do
    -- The whole name: cosign-linux-amd64 is also a prefix of other rows.
    local h, name = l:match("^(%x+)%s+%*?(%S+)%s*$")
    if name == asset then want = want or h end
end
if not want then cannot("asset-not-in-manifest:" .. asset) end
fetch(asset)
got = sha256(asset)
if got ~= want then
    failed("sha256", "SHA256 MISMATCH on " .. asset .. " against the pinned manifest",
        "  expected: " .. want, "  got:      " .. got, "The binary was NOT executed.")
end

-- ---- can this host run it? --------------------------------------------------
-- Asked before check 2, so that a refusal there means cosign ran and said no.
local bin = TMP .. "/" .. asset
run{ "chmod", "+x", "--", bin }
if not run{ bin, "version" }.ok then
    cannot("binary-not-executable-here", asset .. " (chosen for " .. platform .. ") matches its SHA256 but does not run here.",
        "Likely: a wrong platform row in " .. PIN .. ", a noexec " .. cache .. ", or a missing loader.")
end

-- ---- check 2: did sigstore publish these bytes? ------------------------------
for _, name in ipairs{ asset, pin.checksums } do
    local r = run({ bin, "verify-blob", TMP .. "/" .. name, "--bundle", TMP .. "/" .. name .. ".sigstore.json",
        "--certificate-identity", pin.certificate_identity, "--certificate-oidc-issuer", pin.certificate_oidc_issuer }, 600)
    if not r.ok then
        failed("sigstore", "SIGSTORE SELF-VERIFICATION FAILED on " .. name,
            "The bytes match the pin, and sigstore does not confirm them.", text.trim(r.stderr or ""))
    end
end

if not run{ "mv", "-f", "--", bin, installed }.ok then cannot("install-failed") end
log.raw(installed)

-- $HOME is shared with the builder toolbox, so the file is already there. This
-- only warns: a host without a toolbox is normal.
local box = setting("TILLANDSIAS_BUILDER_TOOLBOX", "tillandsias-builder")
local list = run{ "toolbox", "list" }
if list.ok and list.stdout:find(box, 1, true) and not run({ "toolbox", "run", "--container", box, installed, "version" }, 120).ok then
    log.raw("[ensure-cosign] verified on the host, but it does not run inside " .. box .. ".")
end
finish("verified:1/1", "ok:ensure-cosign:verified", 0)
