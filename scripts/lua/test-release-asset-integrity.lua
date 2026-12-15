#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:756-rfdr, order:1407-6jr8, order:1425-8wir, order:2601-a9wr, spec:ci-release
--
-- test-release-asset-integrity.lua — fixture for
-- scripts/check-release-asset-integrity.sh. Ported from
-- scripts/test-release-asset-integrity.sh (2601-a9wr); keeps the verdict line
-- the litmus pins: ok:release-asset-integrity-fixture:14.
--
-- WHAT IT GUARDS. On the published v0.4.260815.1, install-windows.ps1 had no
-- cosign bundle and appeared in no SHA256SUMS: the only asset of 29 with no way
-- for a downloader to verify it, and the one README.md tells Windows users to
-- pipe straight into their shell. It shipped bare for two independent reasons,
-- neither of which produced any output: the Windows job's signing loop was an
-- ALLOW-LIST, and the step staging the installer ran after it.
--
-- WHY THE CHECK IS NOT "COUNT UNSIGNED ASSETS". Four of the five bundle-less
-- assets in that release were legitimately covered: named in a signed manifest,
-- or themselves a manifest whose every entry is signed. A gate that flagged all
-- five would cry wolf four times and get switched off. Scenario 3 is that
-- negative control.
--
-- Manifests are written with hash.sha256 in the "<hex>  <name>" format
-- sha256sum prints, so the fixture needs no digest tool on the host (the .sh
-- carried a sha256sum/shasum dispatch for macOS, 851-28b5).
--
-- Usage: tillandsias-plan script run scripts/lua/test-release-asset-integrity.lua

local fixture = require "common.fixture"
local T = fixture.new("release-asset-integrity-fixture")
local CHECK = fixture.repo_root() .. "/scripts/check-release-asset-integrity.sh"
local BASE_PATH = env.get("PATH") or "/usr/bin:/bin"
local W = T:scratch()

-- A release tree: dir name -> { rel, abs }.
local function tree(name)
    local d = { rel = W.rel .. "/" .. name, abs = W.abs .. "/" .. name }
    fs.mkdir(d.rel)
    return d
end
local function put(d, name, bytes) fs.write(d.rel .. "/" .. name, bytes) end
local function sig(d, name) fs.write(d.rel .. "/" .. name .. ".cosign.bundle", "") end -- presence is what the rule reads
local function manifest(d, mname, names)
    local lines = {}
    for _, n in ipairs(names) do
        lines[#lines + 1] = hash.sha256(fs.read(d.rel .. "/" .. n) or "") .. "  " .. n
    end
    fs.write(d.rel .. "/" .. mname, table.concat(lines, "\n") .. "\n")
end

-- Run the checker over a tree. extra_env adds to PATH-only env; path_prefix
-- puts a stub dir first on PATH.
local function check(d, extra_env, path_prefix)
    local e = { PATH = (path_prefix and (path_prefix .. ":") or "") .. BASE_PATH }
    for k, v in pairs(extra_env or {}) do e[k] = v end
    local r = T:run{ fixture.posix_shell(), CHECK, d.abs, env = e }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function scenario(name, d, want_rc, want)
    local rc, out = check(d)
    T:arm(name, rc == want_rc and text.contains(out, want),
        "want rc=" .. want_rc .. " matching [" .. want .. "], got rc=" .. rc .. " [" .. out .. "]")
end

-- 1. the shipped defect: a standalone script with no bundle and in no manifest.
local d = tree("bare-installer")
put(d, "tillandsias-windows-x64.zip", "zip\n"); put(d, "install-windows.ps1", "script\n")
manifest(d, "SHA256SUMS-windows", { "tillandsias-windows-x64.zip" }); sig(d, "SHA256SUMS-windows")
scenario("1 bare installer is caught", d, 1, "install-windows.ps1 has no integrity path")

-- 2. the fix: the installer is BOTH signed and named in the signed manifest.
d = tree("fixed")
put(d, "tillandsias-windows-x64.zip", "zip\n"); put(d, "install-windows.ps1", "script\n")
manifest(d, "SHA256SUMS-windows", { "tillandsias-windows-x64.zip", "install-windows.ps1" })
sig(d, "SHA256SUMS-windows"); sig(d, "tillandsias-windows-x64.zip"); sig(d, "install-windows.ps1")
scenario("2 signed + manifested passes", d, 0, "ok:release-asset-integrity:3 of 3 checked")

-- 3. NEGATIVE CONTROL: transitive coverage must NOT be flagged. Neither the
-- zip nor the exe carries its own bundle; both are named in a signed manifest.
d = tree("transitive")
put(d, "tillandsias-windows-x64.zip", "zip\n"); put(d, "tillandsias-tray.exe", "exe\n")
manifest(d, "SHA256SUMS-windows", { "tillandsias-windows-x64.zip", "tillandsias-tray.exe" }); sig(d, "SHA256SUMS-windows")
scenario("3 transitively covered not flagged", d, 0, "ok:release-asset-integrity:3 of 3 checked")

-- 4. an unsigned manifest whose entries are each signed is still trustworthy
-- (the real SHA256SUMS on the Linux half).
d = tree("manifest-of-signed")
put(d, "install.sh", "a\n"); put(d, "tillandsias-linux-x86_64", "b\n")
manifest(d, "SHA256SUMS", { "install.sh", "tillandsias-linux-x86_64" })
sig(d, "install.sh"); sig(d, "tillandsias-linux-x86_64")
scenario("4 manifest of signed files is covered", d, 0, "ok:release-asset-integrity:3 of 3 checked")

-- 5. an UNSIGNED manifest naming UNSIGNED files vouches for nothing: a plain
-- checksum file is a claim, not evidence.
d = tree("unsigned-manifest")
put(d, "install-windows.ps1", "a\n")
manifest(d, "SHA256SUMS-windows", { "install-windows.ps1" })
scenario("5 unsigned manifest vouches for nothing", d, 1, "install-windows.ps1 has no integrity path")

-- 6. a newly-added script is caught: the old allow-list left anything added
-- later unsigned, silently.
d = tree("new-script")
put(d, "tillandsias-windows-x64.zip", "zip\n")
manifest(d, "SHA256SUMS-windows", { "tillandsias-windows-x64.zip" }); sig(d, "SHA256SUMS-windows")
put(d, "setup-extras.ps1", "brand new\n")
scenario("6 newly added asset is caught", d, 1, "setup-extras.ps1 has no integrity path")

-- 7. BYTES (1407-6jr8): an asset truncated AFTER it was manifested keeps its
-- bundle and manifest line, so every name-level rule still holds. Premise
-- first: the untouched tree passes, so the refusal is caused by the bytes.
d = tree("truncated")
local TARBALL = "tillandsias-tray-1.0-macos-arm64.tar.gz"
put(d, TARBALL, "tarball bytes\n"); put(d, "Tillandsias.dmg", "dmg bytes\n")
manifest(d, "SHA256SUMS-macos", { TARBALL, "Tillandsias.dmg" })
sig(d, TARBALL); sig(d, "Tillandsias.dmg")
scenario("7a premise: the untouched tree passes", d, 0, "ok:release-asset-integrity:3 of 3 checked")
put(d, TARBALL, "")
scenario("7b a 0-byte asset with its bundle kept is refused", d, 1,
    TARBALL .. " (per SHA256SUMS-macos): the bytes do not match")
-- The two remedies must not merge again: a changed-bytes refusal that sends its
-- reader to "fix signing" gets the corruption re-signed (macuahuitl).
local _, out7 = check(d)
T:arm("7c the bytes refusal gives the re-stage remedy, not the signing one",
    text.contains(out7, "Re-stage the artifact from the build output")
        and not text.contains(out7, "for artifact in") and not text.contains(out7, "has no integrity path"),
    "[" .. out7 .. "]")

-- 8. cosign verify-blob, opt-in: a stub cosign that rejects every bundle turns
-- into a refusal naming the asset; with the identity unset the skip is NAMED.
local function stub(name, body)
    local s = { rel = W.rel .. "/" .. name, abs = W.abs .. "/" .. name }
    fs.mkdir(s.rel)
    fs.write(s.rel .. "/cosign", body)
    T:must{ "chmod", "+x", s.abs .. "/cosign" }
    return s.abs
end
local reject = stub("stub-bin", "#!/bin/sh\nexit 1\n")
d = tree("cosign")
put(d, "install.sh", "a\n"); sig(d, "install.sh")
local ID = { RELEASE_VERIFY_COSIGN_IDENTITY_REGEXP = ".*" }
local rc, out = check(d, ID, reject)
T:arm("8a a bundle cosign rejects is refused",
    rc == 1 and text.contains(out, "install.sh (cosign verify-blob against install.sh.cosign.bundle)"),
    "rc=" .. rc .. " [" .. out .. "]")
rc, out = check(d) -- the identity variable is absent: proc env is PATH only
T:arm("8b unset is a named skip, not a silent pass",
    rc == 0 and text.contains(out, "skip:cosign-verify-blob:no RELEASE_VERIFY_COSIGN_IDENTITY_REGEXP")
        and text.contains(out, "ok:release-asset-integrity:1 of 1 checked"),
    "rc=" .. rc .. " [" .. out .. "]")

-- 9. A COSIGN REFUSAL IS NOT A BYTE MEASUREMENT (1425-8wir). v56.9.27.1: all
-- five Windows assets were refused seconds after the same job signed them,
-- their sha256 matched, and the report said "the bytes changed ... Re-stage",
-- having discarded cosign's reason. The refusal carries cosign's words and
-- prescribes no re-stage.
local idstub = stub("idstub-bin", table.concat({
    "#!/bin/sh",
    "echo 'Error: none of the expected identities matched what was in the certificate, got subjects [https://github.com/elsewhere/x/.github/workflows/release.yml@refs/tags/v1] with issuer https://token.actions.githubusercontent.com' >&2",
    "echo 'main.go:74: error during command execution: none of the expected identities matched' >&2",
    "exit 1",
}, "\n") .. "\n")
rc, out = check(d, ID, idstub)
T:arm("9a the refusal carries cosign's own reason",
    rc == 1 and text.contains(out, "cosign verify-blob REFUSED")
        and text.contains(out, "none of the expected identities matched"),
    "rc=" .. rc .. " [" .. out .. "]")
T:arm("9b a cosign refusal does not claim the bytes changed",
    not (text.contains(out, "bytes do not match") or text.contains(out, "bytes changed")
        or text.contains(out, "Re-stage the artifact")),
    "[" .. out .. "]")
-- 9c. the v2 retry path: the first call's "bundle does not contain cert" must
-- not mask the retry's own reason.
local rtstub = stub("rtstub-bin", table.concat({
    "#!/bin/sh",
    'case " $* " in',
    "  *\" --new-bundle-format \"*) echo 'Error: verifying bundle: certificate identity mismatch on retry' >&2 ;;",
    "  *) echo 'Error: bundle does not contain cert for verification, please provide public key' >&2 ;;",
    "esac",
    "exit 1",
}, "\n") .. "\n")
rc, out = check(d, ID, rtstub)
T:arm("9c the retry's reason is the one reported",
    rc == 1 and text.contains(out, "certificate identity mismatch on retry"), "rc=" .. rc .. " [" .. out .. "]")

T:finish{
    ok = function(p) return "ok:release-asset-integrity-fixture:" .. p end,
    fail = function(n) return "FAIL: " .. n .. " scenario(s)" end,
}
