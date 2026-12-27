#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:917-zkge, order:2247-fb89
--
-- test-probe-nix-capability-evidence.lua — the nix-capability probe's EVIDENCE
-- must survive a noisy shell. Ported whole from
-- scripts/test-probe-nix-capability-evidence.sh (2247-fb89); arms and
-- assertions unchanged. Since the probe's own Lua port (2026-12-07) the arms
-- drive scripts/lua/probe-nix-capability.lua itself, with fake nix binaries
-- first on PATH, instead of a copy of the shell helper.
--
-- Third-generation defect in probe-nix-capability.sh, found by pirria 2026-08-30:
-- the capable branch captured `nix --version 2>&1 | head -1`, which merges the
-- invoking shell's stderr ahead of nix's stdout. On a host with a chatty
-- ~/.bashrc, head -1 returned the rc warning — pirria's capable row carried a
-- brew-not-found message as its proof that nix answered.
--
-- The verdict was never wrong (exit status branches correctly). The EVIDENCE was,
-- silently, on exactly the hosts with noisy shells. This pins the capture in
-- isolation, with a deliberately noisy command standing in for the noisy shell.
--
--   1 the defect itself: stderr must not become the evidence
--   2 the defect's shape reproduced (2>&1 then first line), so arm 1 has teeth
--   3 version not on the first stdout line: position must not be trusted
--   4 nothing recognisable: say so rather than present noise as a version
--   5 the SHIM branch keeps stderr as its evidence and answers unknown, never
--     not-capable (there, the error IS the evidence)
--   6 MUTANT: a probe that reads stderr+stdout by position fails arm 1's check
--
-- Verdict: ok:probe-nix-capability-evidence:<n> arms | violation:probe-nix-capability-evidence:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("probe-nix-capability-evidence")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local PROBE = "scripts/lua/probe-nix-capability.lua"
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end

local W = T:scratch("fakes")
local function fake(dir, body)
    T:must{ "mkdir", "-p", W.abs .. "/" .. dir }
    fs.write(W.rel .. "/" .. dir .. "/nix", "#!/usr/bin/env bash\n" .. body)
    T:must{ "chmod", "+x", W.abs .. "/" .. dir .. "/nix" }
    return W.abs .. "/" .. dir
end
-- Runs the probe (or a mutant of it) with DIR first on PATH; returns the
-- parsed JSON record, the verdict line and the result.
local function probe(dir, script)
    local r = T:run{ PLAN, "script", "run", script or PROBE, "--", "fixture-host",
        cwd = ROOT, env = { PATH = dir .. ":/usr/bin:/bin" } }
    local lines = text.lines(text.trim(r.stdout or ""))
    local ok, rec = pcall(json.parse, lines[#lines - 1] or "")
    return (ok and type(rec) == "table") and rec or {}, lines[#lines] or "", r
end

local noisy = fake("noisy", 'echo "bash: brew: command not found" >&2\necho "warning: some rc noise" >&2\necho "nix (Nix) 2.34.8"\n')
local rec, v, r = probe(noisy)
local got = tostring(rec.detail)
T:arm("1 a noisy shell's stderr does not become the evidence",
    r.code == 0 and v == "ok:probe-nix-capability:capable" and rec.verdict == "capable"
    and got == "nix (Nix) 2.34.8", v .. " detail=" .. got)

-- The old capture, stdout and stderr merged in arrival order, first line kept.
local old = T:run{ SH, "-s", env = { BIN = noisy .. "/nix" }, stdin = '"$BIN" --version 2>&1\n' }
local old_way = (text.lines(old.stdout or "")[1]) or ""
T:arm("2 the old 2>&1 first-line capture still reproduces the defect",
    old_way ~= "nix (Nix) 2.34.8", "old capture=" .. old_way)

rec = probe(fake("banner", 'echo "some banner line"\necho "nix (Nix) 2.34.8"\n'))
T:arm("3 the version is found by content, not by line position", rec.detail == "nix (Nix) 2.34.8", tostring(rec.detail))

rec = probe(fake("mute", 'echo "totally unrelated output"\n'))
T:arm("4 nothing recognisable is said, never presented as a version",
    tostring(rec.detail):find("no recognisable version line", 1, true) ~= nil, tostring(rec.detail))

rec, v, r = probe(fake("shim", 'echo "shim: host binary /usr/bin/nix not found" >&2\nexit 1\n'))
T:arm("5 a nix that does not answer is unknown, with its stderr as evidence",
    r.code == 0 and v == "could-not-run:probe-nix-capability:unknown"
    and tostring(rec.detail):find("host binary /usr/bin/nix not found", 1, true) ~= nil, v .. " detail=" .. tostring(rec.detail))

-- MUTANT: evidence taken as the first line of stderr..stdout. Arm 1's check
-- must refuse it, or arm 1 has no teeth against the real probe.
local src = fs.read(PROBE) or ""
local needle = "version_evidence(nx.stdout)"
local M = T:scratch("mutant")
local mut = src:gsub(needle:gsub("%p", "%%%0"), "first_line((nx.stderr or \"\") .. (nx.stdout or \"\"))", 1)
fs.write(M.rel .. "/probe.lua", mut)
rec = probe(noisy, M.abs .. "/probe.lua")
T:arm("6 MUTANT: a position-based capture is caught by arm 1's check",
    mut ~= src and rec.detail ~= "nix (Nix) 2.34.8", tostring(rec.detail))

T:finish()
