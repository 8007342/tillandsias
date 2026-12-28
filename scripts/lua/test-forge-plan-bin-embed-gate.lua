#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2690-3msj, spec:default-image
-- @env PATH
-- @env HOME
-- @env CARGO_HOME
-- @env RUSTUP_HOME
--
-- test-forge-plan-bin-embed-gate.lua — the shared gate of the forge
-- tillandsias-plan staging contract, BEHAVIOURALLY: crates/tillandsias-embed
-- build.rs, compiled for a linux target, in a detached scratch worktree of
-- HEAD whose images/default/policy-bin/ holds no tillandsias-plan (the router
-- sidecar is copied in, so only the decider is missing):
--   1  no opt-out            build FAILS naming refused:forge-image:no-plan-binary
--   2  opt-out=1             build passes, with the WARNING naming the variable
--   3  opt-out + release=1   build FAILS naming refused:forge-image:plan-optional-in-release
--   n  NEGATIVE CONTROL      with a (stub) decider staged, no refusal and no WARNING
-- Runs cargo (check, not build). Size long; post-build phase.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-plan-bin-embed-gate.lua

local NAME = "forge-plan-bin-embed-gate"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local SIDECAR = ROOT .. "/images/router/tillandsias-router-sidecar"
if not fs.exists("images/router/tillandsias-router-sidecar") then
    verdict.could_not_run(NAME, "the router sidecar is not staged here (bash scripts/build-sidecar.sh); the embed build needs it")
end
-- A host with no C linker (an immutable desktop outside its build toolbox)
-- cannot compile a build script at all: name that, never a red verdict.
local cc = proc.run({ argv = { "sh", "-c", "command -v cc" }, timeout_ms = 10000 })
if cc.code ~= 0 then
    verdict.could_not_run(NAME, "no C linker (cc) on PATH, so no build script compiles here; run it where cargo builds (e.g. the builder toolbox)")
end
local REL = "target/plan-scratch/forge-plan-embed-" .. time.iso_utc():gsub("[^%w]", "") .. "-" .. tostring(math.random(100000, 999999))
local W = ROOT .. "/" .. REL
local WT = W .. "/wt"
fs.mkdir(REL)
local add = proc.run({ argv = { "git", "worktree", "add", "--detach", "-q", WT, "HEAD" }, timeout_ms = 120000 })
if add.code ~= 0 then verdict.could_not_run(NAME, "git worktree add failed: " .. (add.stderr or "")) end
local function cleanup()
    proc.run({ argv = { "git", "worktree", "remove", "--force", WT }, timeout_ms = 60000 })
    proc.run({ argv = { "rm", "-rf", W }, timeout_ms = 60000 })
end
proc.run({ argv = { "cp", SIDECAR, WT .. "/images/router/tillandsias-router-sidecar" }, timeout_ms = 30000 })
proc.run({ argv = { "rm", "-f", WT .. "/images/default/policy-bin/tillandsias-plan" }, timeout_ms = 10000 })

local failed, total = {}, 0
local function arm(name, cond, got)
    total = total + 1
    got = got and tostring(got):gsub("\n", " | "):sub(-600) or nil
    if cond then out.line("ok:   " .. name) else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got))
        failed[#failed + 1] = name
    end
end
local function has(s, n) return s:find(n, 1, true) ~= nil end
local function check(extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), CARGO_HOME = env.get("CARGO_HOME") or "",
        RUSTUP_HOME = env.get("RUSTUP_HOME") or "", CARGO_TARGET_DIR = W .. "/target",
        TILLANDSIAS_FORGE_PLAN_OPTIONAL = "", TILLANDSIAS_RELEASE_BUILD = "" }
    for k, v in pairs(extra) do e[k] = v end
    local r = proc.run({ argv = { "cargo", "check", "-p", "tillandsias-embed" }, cwd = WT, env = e, timeout_ms = 1200000 })
    return r.code or -1, (r.stdout or "") .. (r.stderr or "")
end

local rc, o = check({})
arm("1 no staged decider, no opt-out: the embed build fails with refused:forge-image:no-plan-binary",
    rc ~= 0 and has(o, "refused:forge-image:no-plan-binary"), rc .. " " .. o)
rc, o = check({ TILLANDSIAS_FORGE_PLAN_OPTIONAL = "1" })
arm("2 opt-out set: the embed build passes and warns, naming TILLANDSIAS_FORGE_PLAN_OPTIONAL",
    rc == 0 and has(o, "WARNING skip:forge-image:no-plan-binary") and has(o, "TILLANDSIAS_FORGE_PLAN_OPTIONAL=1"), rc .. " " .. o)
rc, o = check({ TILLANDSIAS_FORGE_PLAN_OPTIONAL = "1", TILLANDSIAS_RELEASE_BUILD = "1" })
arm("3 opt-out in a release build: refused:forge-image:plan-optional-in-release",
    rc ~= 0 and has(o, "refused:forge-image:plan-optional-in-release"), rc .. " " .. o)
fs.write(REL .. "/wt/images/default/policy-bin/tillandsias-plan", "#!/bin/sh\nexit 0\n")
rc, o = check({})
arm("n NEGATIVE CONTROL: with a decider staged the build passes with no refusal and no WARNING",
    rc == 0 and not has(o, "no-plan-binary"), rc .. " " .. o)

cleanup()
if #failed > 0 then verdict.emit("refused:" .. NAME .. ":" .. #failed .. "-of-" .. total, 1) end
verdict.emit("ok:" .. NAME .. ":" .. total, 0)
