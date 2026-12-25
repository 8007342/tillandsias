#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY SSL_CERT_FILE CURL_CA_BUNDLE
-- @trace order:1324-ujvb, order:2360-ud6i, order:2890-myhr, spec:ci-release
--
-- test-ensure-cosign.lua — POSITIVE CONTROL FIRST, then the negatives: a verifier that
-- says "Verified OK" tells you nothing until you have watched it say anything else. If a
-- negative arm verifies, every downstream cosign:verified is worthless while it still reads
-- as proof. Needs the network and the transparency log; a host that cannot reach them
-- SKIPS by name, which is could-not-run and never a pass. Ported from the .sh (2360-ud6i).
--
--   0 the pin is complete and read key-anchored, not as a substring of its own prose
--   1 POSITIVE: the manifest and the binary match the pin, and cosign verifies its release
--   2-4 NEGATIVE: a tampered blob, a wrong identity and a wrong OIDC issuer are rejected
--   5 a host that is not this one reports could-not-run, never verification-failed: a
--     platform with no pinned row, and a binary that will not execute here
--   6 ensure-cosign.lua installs, then finds what it installed, and leaves no temp dir
--   7 its OWN failures: a wrong manifest hash, a tampered binary and a wrong identity each
--     exit 1, name the check and install nothing; the first two never execute the binary
--   8 no curl answer is could-not-run, exit 0
-- Arms 7 and 8 run a copy with its own pin, and a curl that serves the files fetched above.
--
-- Verdict: ok:ensure-cosign-fixture:<n> | violation:ensure-cosign-fixture:<n>-failed
--        | skip:ensure-cosign-fixture:no-network | :unsupported-platform:<os>/<arch>

local fixture = require "common.fixture"
local T = fixture.new("ensure-cosign-fixture")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local W = T:scratch()
local FIN = { ok = function(n) return "ok:ensure-cosign-fixture:" .. n end }

-- The runner hands a child a base env: a forge's proxy must reach curl and cosign.
local NET = {}
for _, k in ipairs{ "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "no_proxy", "NO_PROXY", "SSL_CERT_FILE", "CURL_CA_BUNDLE" } do
    local v = env.get(k)
    if v and v ~= "" then NET[k] = v end
end
local function with(t) for k, v in pairs(NET) do if t[k] == nil then t[k] = v end end return t end
local function tool(argv)
    argv.env, argv.timeout_ms = with({}), 600000
    return T:run(argv)
end

local pin, assets = {}, {}
for l in (fs.read("scripts/cosign-release.pin") .. "\n"):gmatch("([^\n]*)\n") do
    local plat, a = l:match("^platform=([^=]*)=(.*)$")
    if plat then assets[plat] = assets[plat] or a
    else
        local k, v = l:match("^([%w_]+)=(.*)$")
        if k and pin[k] == nil then pin[k] = v end
    end
end
local missing = {}
for _, k in ipairs{ "version", "checksums", "checksums_sha256", "certificate_identity", "certificate_oidc_issuer" } do
    if (pin[k] or "") == "" then missing[#missing + 1] = k end
end
T:arm("0 all five pin fields are present", #missing == 0, table.concat(missing, " "))
local sum = pin.checksums_sha256 or ""
T:arm("0 checksums_sha256 is a 64-hex digest, not a comment", #sum == 64 and sum:find("^[0-9a-f]+$"), sum)
if #missing > 0 then T:finish(FIN) end

local function uname(flag) return text.trim(T:run{ "uname", flag }.stdout or ""):lower() end
local os_, arch = uname("-s"), uname("-m")
local asset = assets[os_ .. "/" .. arch]
if not asset then T:skip("unsupported-platform:" .. os_ .. "/" .. arch) end
local BASE = "https://github.com/sigstore/cosign/releases/download/" .. pin.version .. "/"
local function fetch(name, to) return tool{ "curl", "--proto", "=https", "--tlsv1.2", "-sSfL", BASE .. name, "-o", W.abs .. "/" .. to }.code == 0 end
if not (fetch(asset, "c") and fetch(asset .. ".sigstore.json", "c.json")) then T:skip("no-network") end

fetch(pin.checksums, "sums")
local function sha(f)
    local r = T:run{ SH, "-s", "--", W.abs .. "/" .. f, stdin = 'if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi\n' }
    return (r.stdout or ""):match("^%x+") or ""
end
local got = sha("sums")
if not T:arm("1 the signed manifest matches the pinned checksums_sha256", got == sum, "expected " .. sum .. ", got " .. got) then T:finish(FIN) end
local want
for l in (fs.read(W.rel .. "/sums") .. "\n"):gmatch("([^\n]*)\n") do
    local h, f = l:match("^(%x+)%s+(%S+)$") -- the whole name: not -kms, not .sbom.json
    if f == asset then want = want or h end
end
got = sha("c")
if not T:arm("1 " .. asset .. " matches the hash the manifest gives it", want == got, "manifest " .. tostring(want) .. ", got " .. got) then T:finish(FIN) end
T:must{ "chmod", "+x", W.abs .. "/c" }
local function verify(blob, id, issuer)
    local r = tool{ W.abs .. "/c", "verify-blob", W.abs .. "/" .. blob, "--bundle", W.abs .. "/c.json", "--certificate-identity", id, "--certificate-oidc-issuer", issuer }
    return r.code, r.stderr
end
local ID, ISS = pin.certificate_identity, pin.certificate_oidc_issuer
local rc, err = verify("c", ID, ISS)
T:arm("1 POSITIVE cosign verifies its OWN release", rc == 0, err)
T:must{ SH, "-s", "--", W.abs .. "/c", W.abs .. "/tampered", stdin = 'cp "$1" "$2" && printf X >> "$2"\n' }
-- A negative counts only if cosign RAN and said no: an unspawnable one is nil.
local function rejected(name, code) T:arm(name, code ~= nil and code ~= 0, "rc=" .. tostring(code) .. ": it verified, or never ran") end
rejected("2 a mutated binary is rejected", (verify("tampered", ID, ISS)))
rejected("3 a wrong certificate identity is rejected", (verify("c", "attacker@example.com", ISS)))
rejected("4 a wrong OIDC issuer is rejected", (verify("c", ID, "https://token.actions.githubusercontent.com")))

local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local ENSURE = "scripts/lua/ensure-cosign.lua"
local function shim(dir, name, body)
    fs.mkdir(W.rel .. "/" .. dir)
    fs.write(W.rel .. "/" .. dir .. "/" .. name, "#!/usr/bin/env bash\n" .. body)
    T:must{ "chmod", "+x", W.abs .. "/" .. dir .. "/" .. name }
    return W.abs .. "/" .. dir
end
-- The cosign: line, the verdict line and the exit status.
local function ensure(cache, root, dir)
    local r = T:run{ PLAN, "script", "run", "--timeout", "10m", ENSURE, cwd = root, timeout_ms = 600000, env_unset = { "TILLANDSIAS_*" },
        env = with{ PATH = (dir and dir .. ":" or "") .. env.get("PATH"), TILLANDSIAS_COSIGN_CACHE = W.abs .. "/cache-" .. cache,
            TILLANDSIAS_REPO_ROOT = root, TILLANDSIAS_PLAN_BIN = PLAN } }
    local l = text.lines(text.trim(r.stdout or ""))
    return r.code, l[1] or "", l[2] or "", #l
end
local function left(cache) -- every name in a cache, temp dirs included
    return text.trim(T:run{ "ls", "-A", W.abs .. "/cache-" .. cache }.stdout or "")
end
local function uname_shim(dir, s_, m) return shim(dir, "uname", 'case "${1:-}" in -m) echo ' .. m .. " ;; *) echo " .. s_ .. " ;; esac\n") end

local o, v, n
rc, o, v = ensure("a", ROOT, uname_shim("sunos", "SunOS", "sparc64"))
T:arm("5 an unpinned platform is could-not-run:unsupported-platform", o == "cosign:could-not-run:unsupported-platform:sunos/sparc64", o)
T:arm("5 and exits 0: it is not a failure", rc == 0 and v:find("^skip:ensure%-cosign:unsupported") ~= nil, "rc=" .. tostring(rc) .. " " .. v)
rc, o = ensure("b", ROOT, uname_shim("darwin", "Darwin", "arm64"))
if os_ == "darwin" then -- the shim describes the truth here
    T:arm("5 a native darwin verifies", o == "cosign:verified:1/1", o)
else
    T:arm("5 a darwin binary here is could-not-run, never verification-failed", o == "cosign:could-not-run:binary-not-executable-here", o)
    T:arm("5 and exits 0 with nothing installed", rc == 0 and left("b") == "", "rc=" .. tostring(rc) .. " left=" .. left("b"))
end
rc, o, v, n = ensure("c", ROOT)
T:arm("6 a clean cache ends verified and installed, with no temp dir left",
    rc == 0 and o == "cosign:verified:1/1" and v == "ok:ensure-cosign:verified" and n == 2 and left("c") == "cosign-" .. pin.version,
    tostring(rc) .. " " .. o .. " " .. v .. " left=" .. left("c"))
rc, o = ensure("c", ROOT, shim("nocurl", "curl", "exit 7\n"))
T:arm("6 a second run finds it without downloading", rc == 0 and o == "cosign:already-verified:1/1", tostring(rc) .. " " .. o)

-- A copy of the script whose pin has one field changed. Its curl serves the
-- files already fetched; `exec` counts runs of the served binary.
fetch(pin.checksums .. ".sigstore.json", "sums.json")
local function variant(dir, key, value)
    fs.mkdir(W.rel .. "/" .. dir .. "/scripts/lua")
    fs.write(W.rel .. "/" .. dir .. "/" .. ENSURE, fs.read(ENSURE))
    local p = {}
    for l in fs.read("scripts/cosign-release.pin"):gmatch("[^\n]+") do
        p[#p + 1] = key and l:find("^" .. key .. "=") and key .. "=" .. value or l
    end
    fs.write(W.rel .. "/" .. dir .. "/scripts/cosign-release.pin", table.concat(p, "\n") .. "\n")
    return W.abs .. "/" .. dir
end
local function serve(dir, binary)
    return shim(dir, "curl", '[ "$1" = --version ] && exit 0\nfor a in "$@"; do case "$a" in https://*) u="${a##*/}" ;; esac; o="$a"; done\n'
        .. 'case "$u" in\n  ' .. pin.checksums .. ") f=sums ;;\n  " .. pin.checksums .. ".sigstore.json) f=sums.json ;;\n  "
        .. asset .. ") f=" .. binary .. " ;;\n  " .. asset .. ".sigstore.json) f=c.json ;;\n  *) exit 22 ;;\nesac\n"
        .. 'cp "' .. W.abs .. '/$f" "$o"\n')
end
rc, o = ensure("d", variant("v-same"), serve("serve", "c"))
T:arm("7 CONTROL the copy with the real pin verifies from the served files", rc == 0 and o == "cosign:verified:1/1", tostring(rc) .. " " .. o)
local function refuses(name, cache, root, dir, check)
    rc, o, v = ensure(cache, root, dir)
    T:arm(name, rc == 1 and o == "cosign:verification-failed:" .. check and v == "violation:ensure-cosign:" .. check and left(cache) == "",
        tostring(rc) .. " " .. o .. " " .. v .. " left=" .. left(cache))
end
refuses("7 a manifest that is not the pinned one fails sha256, installs nothing", "e", variant("v-sum", "checksums_sha256", ("0"):rep(64)), W.abs .. "/serve", "sha256")
-- The served binary leaves a mark when it runs: a sha256 refusal must come first.
fs.write(W.rel .. "/marker", "#!/usr/bin/env bash\n: > '" .. W.abs .. "/executed'\n")
refuses("7 a tampered binary fails sha256, installs nothing", "f", W.abs .. "/v-same", serve("serve-bad", "marker"), "sha256")
T:arm("7 and the tampered binary was never executed", not fs.exists(W.rel .. "/executed"), "it ran")
refuses("7 a wrong certificate identity fails sigstore, installs nothing", "g", variant("v-id", "certificate_identity", "attacker@example.com"), W.abs .. "/serve", "sigstore")
rc, o = ensure("h", ROOT, shim("offline", "curl", '[ "$1" = --version ] && exit 0\necho "could not resolve host" >&2\nexit 6\n'))
T:arm("8 no network is could-not-run, exit 0, nothing left", rc == 0 and o == "cosign:could-not-run:download-failed:" .. pin.checksums and left("h") == "", tostring(rc) .. " " .. o .. " left=" .. left("h"))
T:finish(FIN)
