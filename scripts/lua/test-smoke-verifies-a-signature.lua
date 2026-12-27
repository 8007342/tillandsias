#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1273-4mak, spec:binary-signing
--
-- test-smoke-verifies-a-signature.lua — the curl-install smoke verifies AUTHENTICITY, not only
-- integrity. Ported from scripts/test-smoke-verifies-a-signature.sh; same arms, same
-- lines, same verdict line.
--
-- THE DEFECT (1273-4mak): the smoke checked an asset's SHA256 against a SHA256SUMS fetched from
-- the same place as the asset. A substituted asset served with a REGENERATED manifest is
-- self-consistent and passes; only the signature answers "who produced this". ARM 3 pins it.
--
-- THIS FIXTURE RUNS THE RUNBOOK'S OWN TEXT: it extracts the Linux block from §1s of SKILL.md and
-- executes it against a fake release served over file://, with a stub cosign on PATH. The stub
-- models a SIGNATURE, not a verdict: it records the signed bytes and exits 0 only while the
-- artifact still matches them.
--
-- No real-cosign arm: cosign is absent on every fleet host (yoga 2026-09-20, macOS likewise), and
-- could-not-run is never a pass. ARM 1 pins the could-not-run path every host takes today.
--
-- The digest tool is resolved by EXECUTION (1285-vz27): each candidate runs against /dev/null and
-- is kept only if it emits a 64-hex digest, and the chosen one is named (1302-7j8p).
--
-- Usage: tillandsias-plan script run scripts/lua/test-smoke-verifies-a-signature.lua
-- Verdict: ok:smoke-verifies-a-signature:<n>/<n> | blocked:smoke-verifies-a-signature:<f>-failed-of-<n>
--          | skip:smoke-verifies-a-signature:no-sha256-tool (...)

local fixture = require "common.fixture"
local T = fixture.new("smoke-verifies-a-signature")
local ROOT = fixture.repo_root()
local BASH = fixture.which("bash")
if not BASH or BASH == "" then verdict.emit("skip:smoke-verifies-a-signature:no bash", 0) end

local pass, fail = 0, 0
local function ok(s) out.line("ok:   " .. s); pass = pass + 1 end
local function bad(s) out.line("FAIL: " .. s); fail = fail + 1 end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local function hex64(s) return (s or ""):match(("%x"):rep(64)) end

-- Digest resolution by execution.
local DIGEST_CMD, DIGEST_ARGV
for _, cand in ipairs{ { "sha256sum" }, { "shasum", "-a", "256" }, { "openssl", "dgst", "-sha256" } } do
    local bin = fixture.which(cand[1])
    if bin and bin ~= "" then
        local argv = { bin }
        for i = 2, #cand do argv[#argv + 1] = cand[i] end
        local probe = { table.unpack(argv) }; probe[#probe + 1] = "/dev/null"
        local r = T:run(probe)
        if r.code == 0 and hex64(r.stdout) then DIGEST_CMD, DIGEST_ARGV = table.concat(cand, " "), argv; break end
    end
end
if not DIGEST_CMD then
    T:cleanup()
    verdict.emit("skip:smoke-verifies-a-signature:no-sha256-tool (tried sha256sum, shasum -a 256, openssl dgst -sha256)", 0)
end
out.line("digest: " .. DIGEST_CMD .. " (" .. DIGEST_ARGV[1] .. ")")
local function digest(path)
    local a = { table.unpack(DIGEST_ARGV) }; a[#a + 1] = path
    return hex64(T:run(a).stdout) or ""
end

local SKILL = "skills/smoke-curl-install-and-test-e2e/SKILL.md"
local SKILL_TEXT = fs.read(SKILL) or ""
local W = T:scratch("work")

-- ARM 0 — THE PREMISE: an extractable Linux block that probes for cosign.
local block, state = {}, 0   -- 0 seeking marker, 1 seeking fence, 2 inside
for _, l in ipairs(text.lines(SKILL_TEXT)) do
    if state == 0 and l:find("^Linux — use the release") then state = 1 end
    if state == 1 and l == "```bash" then state = 2
    elseif state == 2 then
        if l == "```" then break end
        block[#block + 1] = l
    end
end
fs.write(W.rel .. "/linux-block.sh", #block > 0 and (table.concat(block, "\n") .. "\n") or "")
if #block == 0 then
    bad("ARM 0: no Linux verification block could be extracted from " .. SKILL .. " §1s — the runbook has no signature check to test")
elseif not has(table.concat(block, "\n"), "command -v cosign") then
    bad("ARM 0: the extracted block does not probe for cosign, so it cannot distinguish a missing tool from a bad signature")
else
    ok("ARM 0: the runbook's own Linux block extracted (" .. #block .. " lines) and it probes for cosign")
end

-- A fake release over file://, with a verify.sh carrying the published contract.
local REL = W.rel .. "/release"
fs.mkdir(REL)
local ASSET = REL .. "/tillandsias-linux-x86_64"
fs.write(ASSET, "genuine tillandsias binary\n")
fs.write(REL .. "/verify.sh", [[
#!/usr/bin/env bash
set -euo pipefail
ARTIFACT="${1:?artifact required}"
command -v cosign >/dev/null 2>&1 || { echo "Error: cosign is not installed." >&2; exit 1; }
cosign verify-blob --bundle "${ARTIFACT}.cosign.bundle" "${ARTIFACT}"
echo "Verification succeeded."
]])
fs.write(ASSET .. ".cosign.bundle", "bundle for the genuine bytes\n")

-- The stub: a signature binds to CONTENT.
fs.mkdir(W.rel .. "/stub")
fs.write(W.rel .. "/signed.sha", digest(W.abs .. "/release/tillandsias-linux-x86_64") .. "\n")
local dq = {}
for _, a in ipairs(DIGEST_ARGV) do dq[#dq + 1] = '"' .. a .. '"' end
fs.write(W.rel .. "/stub/cosign", table.concat({
    "#!/usr/bin/env bash",
    "# stub cosign: exits 0 only when the artifact still matches the signed bytes.",
    'art="${@: -1}"',
    'have="$(' .. table.concat(dq, " ") .. ' "$art" 2>/dev/null | grep -oE \'[0-9a-f]{64}\' | head -1)"',
    'want="$(cat "' .. W.abs .. '/signed.sha")"',
    '[ "$have" = "$want" ]',
}, "\n") .. "\n")
T:must{ "chmod", "+x", W.abs .. "/stub/cosign" }

local function run_block(path)
    local r = T:run{ BASH, W.abs .. "/linux-block.sh", cwd = W.abs, timeout_ms = 60000,
        env = { PATH = path, SMOKE_BASE = "file://" .. (W.abs:sub(1, 1) == "/" and "" or "/") .. W.abs .. "/release" } }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l:find("^cosign:") then return l end
    end
    return ""
end
-- 2974-q53a: Git for Windows keeps curl outside /usr/bin, so the stripped PATH gets a wrapper.
local CURL = fixture.which("curl")
local BASEPATH = "/usr/bin:/bin"
if CURL then
    fs.mkdir(W.rel .. "/curl")
    fs.write(W.rel .. "/curl/curl", '#!/bin/sh\nexec "' .. CURL .. '" "$@"\n')
    T:must{ "chmod", "+x", W.abs .. "/curl/curl" }
    BASEPATH = W.abs .. "/curl:" .. BASEPATH
end
local STUBPATH = W.abs .. "/stub:" .. BASEPATH

-- ARM 1 — NO COSIGN: could-not-run, named, and NOT a verified line.
local line = run_block(BASEPATH)
if line == "cosign:could-not-run:cosign-absent" then
    ok("ARM 1: a host without cosign emits cosign:could-not-run:cosign-absent — not a pass, not a failure")
elseif line:find("^cosign:verified") then
    bad("ARM 1: a host WITHOUT cosign reported '" .. line .. "' — a missing tool read as a verified signature, which is the could-not-run-as-ok shape this row exists to remove")
else
    bad("ARM 1: expected cosign:could-not-run:cosign-absent, got '" .. (line ~= "" and line or "<nothing>") .. "'")
end

-- ARM 2 — A GENUINE ARTIFACT VERIFIES (else a refuse-everything block passes 1 and 3).
line = run_block(STUBPATH)
if line == "cosign:verified:1/1" then
    ok("ARM 2: an artifact matching its signature emits cosign:verified:1/1")
else
    bad("ARM 2: a genuine artifact did not verify, got '" .. (line ~= "" and line or "<nothing>") .. "' — the block refuses everything and ARM 3 proves nothing")
end

-- ARM 3 — substitute the asset AND regenerate SHA256SUMS; the signature must still refuse.
fs.write(ASSET, "SUBSTITUTED payload\n")
local sub = digest(W.abs .. "/release/tillandsias-linux-x86_64")
fs.write(REL .. "/SHA256SUMS", sub .. "  tillandsias-linux-x86_64\n")
local want = ((fs.read(REL .. "/SHA256SUMS") or ""):match("^(%S+)")) or ""
if want ~= "" and want == digest(W.abs .. "/release/tillandsias-linux-x86_64") then
    line = run_block(STUBPATH)
    if line:find("^cosign:FAILED:") then
        ok("ARM 3: a substituted asset whose SHA256SUMS entry was regenerated PASSES the hash check and is REFUSED on the signature (" .. line .. ")")
    elseif line:find("^cosign:verified") then
        bad("ARM 3: the substituted asset was reported VERIFIED ('" .. line .. "') — the signature check does not bind to content and adds nothing over the hash")
    else
        bad("ARM 3: expected cosign:FAILED:, got '" .. (line ~= "" and line or "<nothing>") .. "'")
    end
else
    bad("ARM 3: premise broken — the regenerated SHA256SUMS does not validate the substituted asset, so this arm is not exercising the self-consistent-manifest case")
end

-- ARM 4 — COULD-NOT-RUN IS NOT A PASS, IN THE REPORT (§5).
if has(SKILL_TEXT, "signature_verification") and has(SKILL_TEXT, "MUST NOT be reported as an") then
    ok("ARM 4: §5 requires the cosign line in the report's opening lines and forbids an unqualified PASS when it is could-not-run")
else
    bad("ARM 4: §5 does not require the signature line or does not forbid an unqualified PASS — a lane may again verify nothing and file a clean PASS")
end

out.line("")
T:cleanup()
if fail == 0 then verdict.emit("ok:smoke-verifies-a-signature:" .. pass .. "/" .. (pass + fail), 0) end
verdict.emit("blocked:smoke-verifies-a-signature:" .. fail .. "-failed-of-" .. (pass + fail), 1)
