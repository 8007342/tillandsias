#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:meta-orchestration, order:442, order:769-g2wr, order:2376-dcir
--
-- test-e2e-preflight-live-runtime.lua — the destructive e2e gate's eligibility
-- probe must REFUSE (skip:live-runtime-present) while a live Tillandsias forge
-- or shared stack it did not launch is running; otherwise its first step,
-- `podman system reset --force`, wipes a live forge. Lua port of the .sh fixture.
--
-- OFFLINE: a fake `podman` (its `ps` prints $FAKE_PODMAN_PS) and a fake `uname`
-- answering Linux lead PATH. The uname pin keeps every case on the PODMAN
-- branch: on Darwin the preflight asks lsof about the operator's VM image
-- instead, and the verdict followed the real VM (2376-dcir).
--   1 live forge                        -> skip:live-runtime-present
--   2 shared-stack services             -> skip:live-runtime-present
--   3 unrelated containers only         -> eligible
--   4 empty podman output               -> eligible
--   5 live forge + DESTRUCTIVE_RESET_OK=1 -> eligible
--   6 only tillandsias-dev-* containers -> eligible (769-g2wr)
--   7 dev container beside a live forge -> skip:live-runtime-present
--
-- Usage: tillandsias-plan script run scripts/lua/test-e2e-preflight-live-runtime.lua
-- Verdict: ok:e2e-preflight-live-runtime:7 arms | violation:e2e-preflight-live-runtime:<n>-failed

local NAME = "e2e-preflight-live-runtime"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PREFLIGHT = ROOT .. "/scripts/e2e-preflight.sh"
if not pcall(fs.read, "scripts/e2e-preflight.sh") then verdict.could_not_run(NAME, "cannot read scripts/e2e-preflight.sh") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/e2e-preflight-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/bin"); fs.mkdir(REL .. "/run")
fs.write(REL .. "/bin/podman",
    '#!/usr/bin/env bash\nif [ "$1" = "ps" ]; then\n  printf \'%s\\n\' "${FAKE_PODMAN_PS:-}"\n  exit 0\nfi\nexit 0\n')
fs.write(REL .. "/bin/uname", '#!/bin/sh\n[ "${1:-}" = "-s" ] && { echo Linux; exit 0; }\necho Linux\n')
proc.run({ argv = { "chmod", "+x", W .. "/bin/podman", W .. "/bin/uname" } })
proc.run({ argv = { "chmod", "700", W .. "/run" } })

local SH = fixture.posix_shell()
local function eligibility(ps, reset_ok)
    local e = { PATH = W .. "/bin:" .. (env.get("PATH") or ""), HOME = env.get("HOME"),
        XDG_RUNTIME_DIR = W .. "/run", FAKE_PODMAN_PS = ps }
    if reset_ok then e.TILLANDSIAS_DESTRUCTIVE_RESET_OK = reset_ok end
    local r = proc.run({ argv = { SH, PREFLIGHT, "eligibility" }, cwd = ROOT, timeout_ms = 60000, env = e })
    return text.trim(r.stdout or "")
end

local SKIP, ELIG = "skip:live-runtime-present", "eligible"
local cases = {
    { "1 a live forge is refused", "tillandsias-tillandsias-forge\ncontainer-other", nil, SKIP },
    { "2 a shared stack is refused", "tillandsias-git-mirror\ntillandsias-vault", nil, SKIP },
    { "3 unrelated containers only are eligible", "some-other-container\nnginx", nil, ELIG },
    { "4 empty podman output is eligible", "", nil, ELIG },
    { "5 the operator override makes a live forge eligible", "tillandsias-tillandsias-forge", "1", ELIG },
    { "6 only dev-environment containers are eligible (769-g2wr)", "tillandsias-dev-inference\ntillandsias-dev-proxy", nil, ELIG },
    { "7 a dev container beside a live forge is still refused", "tillandsias-dev-inference\ntillandsias-tillandsias-forge", nil, SKIP },
}
for _, c in ipairs(cases) do
    local v = eligibility(c[2], c[3])
    arm(c[1], v == c[4], "'" .. v .. "' (expected " .. c[4] .. ")")
end

proc.run({ argv = { "rm", "-rf", W } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
