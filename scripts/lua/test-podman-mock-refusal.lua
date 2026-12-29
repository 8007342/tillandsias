#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace spec:litmus-framework, order:797-p2xa, order:1073-dqtx
--
-- test-podman-mock-refusal.lua — order 797-p2xa, the NESTED half. PORTED from
-- scripts/test-podman-mock-refusal.sh, same scenarios and controls; the measured
-- history (four hours on 2026-08-17 across three wrong diagnoses, because a mock
-- that answered SUCCESS with EMPTY output surfaced only as downstream "atomic
-- rename failed" and "invalid gh JSON: EOF") is in
-- `git log -p -- scripts/test-podman-mock-refusal.sh`.
--
-- Drives scripts/test-support/podman-mock.sh, with its state kept in this
-- fixture's scratch. Three properties, each with the control that makes it
-- non-vacuous:
--   1 REFUSAL: an unhandled invocation exits 97 (exactly: a refusal that
--     degraded into another failure is non-zero too) with a typed diagnostic on
--     stderr and NOTHING on stdout, at every dispatch level. Control: two absurd
--     verbs, and each REFUSED line names its own subject and not the other's
--     (read the REFUSED line only: `full argv:` echoes the verb, which made the
--     first .sh draft vacuous, mutation MC4b).
--   2 DELIBERATE NO-OPS STAY NO-OPS: network/compose/system exit 0, silently.
--   3 HANDLED ARMS ARE UNCHANGED, the other half of "too broad"; and the
--     797-vv3n `--remote --url <u> run ... gh api user/repos` shape still
--     reaches the run arm.
-- The bare `image inspect <tag>` answers with an rc and no payload (1073-dqtx):
-- 0 when the image is present, podman's 125 when it is absent.
--
-- One `ok:   <scenario>` line each.
-- Verdict: ok:podman-mock-refusal:<n> arms | violation:podman-mock-refusal:<n>-failed
-- (the .sh printed `ok: all podman-mock-refusal scenarios passed`).

local fixture = require "common.fixture"
local T = fixture.new("podman-mock-refusal")
local ROOT = fixture.repo_root()
local MOCK = ROOT .. "/scripts/test-support/podman-mock.sh"
local REFUSAL_EXIT = 97
local W = T:scratch("state")
local STATE = W.abs .. "/state"

if T:run{ "test", "-x", MOCK }.code ~= 0 then T:refuse("mock-missing", MOCK .. " missing or not executable") end

local stateful = false
local function mock(...)
    local spec = { MOCK, ... }
    spec.env = { PATH = env.get("PATH") or "/usr/bin:/bin", LITMUS_PODMAN_STATE_DIR = STATE,
        LITMUS_PODMAN_STATEFUL_IMAGES = stateful and "1" or nil }
    local r = T:run(spec)
    return r.code, r.stdout or "", r.stderr or ""
end
local function has(s, needle) return s:find(needle, 1, true) ~= nil end
local function refused_line(err)
    for l in (err .. "\n"):gmatch("([^\n]*)\n") do if has(l, "REFUSED: unrecognized") then return l end end
    return ""
end
local function show(rc, o, e) return "rc=" .. tostring(rc) .. " stdout=[" .. o .. "] stderr=[" .. e .. "]" end

-- 1: the absurd subcommand.
local rc, o, e = mock("frobnicate-the-widget", "--with-jam")
T:arm("absurd-subcommand-refused-nonzero-and-named",
    rc == REFUSAL_EXIT and o == "" and has(e, "REFUSED: unrecognized subcommand: frobnicate-the-widget"), show(rc, o, e))

-- 2: the diagnostic names THIS subcommand, not a canned one.
local a_rc, _, a_err = mock("alpha-not-a-podman-verb")
local b_rc, _, b_err = mock("beta-not-a-podman-verb")
local al, bl = refused_line(a_err), refused_line(b_err)
T:arm("diagnostic-subject-is-interpolated-not-canned",
    a_rc == REFUSAL_EXIT and b_rc == REFUSAL_EXIT
        and has(al, "alpha-not-a-podman-verb") and not has(al, "beta-not-a-podman-verb")
        and has(bl, "beta-not-a-podman-verb") and not has(bl, "alpha-not-a-podman-verb"),
    "alpha: " .. al .. " | beta: " .. bl)

-- 3: global flags; the refusal names the verb, never the flag, and quotes the full argv.
rc, o, e = mock("--remote", "--url", "unix:///x", "frobnicate-the-widget")
T:arm("global-flags-skipped-refusal-names-the-verb-and-quotes-full-argv",
    rc == REFUSAL_EXIT and has(e, "REFUSED: unrecognized subcommand: frobnicate-the-widget")
        and not has(e, "REFUSED: unrecognized subcommand: --remote")
        and has(e, "full argv: podman --remote --url unix:///x frobnicate-the-widget"), show(rc, o, e))

-- 4: no subcommand at all, and flags without a verb.
rc, o, e = mock()
T:arm("bare-invocation-refused", rc == REFUSAL_EXIT and has(e, "REFUSED: unrecognized subcommand: <empty>"), show(rc, o, e))
rc, o, e = mock("--remote", "--url", "unix:///x")
T:arm("flags-without-a-verb-refused", rc == REFUSAL_EXIT and has(e, "REFUSED: unrecognized subcommand: <empty>"), show(rc, o, e))

-- 5: NESTED dispatch, the half the outer arm could not see.
rc, o, e = mock("image", "frobnicate-the-widget")
T:arm("unknown-image-subcommand-refused",
    rc == REFUSAL_EXIT and o == "" and has(e, "REFUSED: unrecognized image subcommand: frobnicate-the-widget"), show(rc, o, e))
rc, o, e = mock("secret", "frobnicate-the-widget")
T:arm("unknown-secret-subcommand-refused",
    rc == REFUSAL_EXIT and o == "" and has(e, "REFUSED: unrecognized secret subcommand: frobnicate-the-widget"), show(rc, o, e))

-- Bare `image inspect <tag>` (1073-dqtx): an rc, never a payload; both directions.
-- The tag is a fixture string, nothing is pulled (check-container-bases.lua greps
-- for tillandsias-*:latest, so it is pinned to a non-latest tag).
local bare_tag = "localhost/tillandsias-git:0.0.0-fixture"
local bare_key = bare_tag:gsub("/", "__slash__"):gsub(":", "__colon__")
rc, o, e = mock("image", "inspect", bare_tag)
T:arm("bare-image-inspect-answers-rc-with-no-payload", rc == 0 and o == "", show(rc, o, e))
fs.mkdir(W.rel .. "/state"); fs.mkdir(W.rel .. "/state/images")
fs.write(W.rel .. "/state/images/" .. bare_key, "mock-build-id\n")
stateful = true
rc, o, e = mock("image", "inspect", bare_tag)
T:arm("bare-image-inspect-usable-when-image-present", rc == 0 and o == "", show(rc, o, e))
T:must{ "rm", "-f", STATE .. "/images/" .. bare_key }
rc, o, e = mock("image", "inspect", bare_tag)
T:arm("bare-image-inspect-unusable-when-image-absent", rc == 125 and o == "", show(rc, o, e))
stateful = false

-- CONTROL: the handled inner arm still answers.
rc, o, e = mock("image", "inspect", "localhost/x:1", "--format", "{{.Size}}")
local zero = false
for l in (o .. "\n"):gmatch("([^\n]*)\n") do if l == "0" then zero = true end end
T:arm("handled-image-inspect-format-unaffected", rc == 0 and zero, show(rc, o, e))

-- 6: deliberate no-ops stay silent successes.
local noop_bad = {}
for _, verb in ipairs({ { "network", "create", "tillandsias-enclave" }, { "compose", "up", "-d" }, { "system", "prune", "-f" } }) do
    rc, o, e = mock(table.unpack(verb))
    if rc ~= 0 or o ~= "" or e ~= "" then noop_bad[#noop_bad + 1] = table.concat(verb, " ") .. " " .. show(rc, o, e) end
end
T:arm("network-compose-system-remain-explicit-no-ops", #noop_bad == 0, table.concat(noop_bad, "; "))

-- 7: handled arms are unchanged.
local handled = {
    { { "version" }, "podman version 5.0.0-mock" },
    { { "--version" }, "podman version 5.0.0-mock" }, -- the flag form require_podman probes with
    { { "info" }, "{}" },
    { { "build", "-t", "localhost/mock:test", "." }, "mock-build-id" },
    { { "ps", "--format", "json" }, nil },
    { { "inspect", "some-container" }, "Secrets" },
    { { "exec", "ctr", "gh", "auth", "status" }, "authenticated" },
    { { "image", "exists", "localhost/x:1" }, nil },
}
local handled_bad = {}
for _, h in ipairs(handled) do
    rc, o, e = mock(table.unpack(h[1]))
    if rc ~= 0 or (h[2] and not has(o, h[2])) then handled_bad[#handled_bad + 1] = table.concat(h[1], " ") .. " " .. show(rc, o, e) end
end
T:arm("handled-arms-still-answer", #handled_bad == 0, table.concat(handled_bad, "; "))

-- 8: the original incident shape end-to-end.
rc, o, e = mock("--remote", "--url", "unix:///x", "run", "--rm", "localhost/git:latest", "gh", "api", "user/repos")
T:arm("remote-form-run-reaches-the-run-arm", rc == 0 and o:sub(1, 16) == '[{"name":"forge"', show(rc, o, e))

T:finish()
