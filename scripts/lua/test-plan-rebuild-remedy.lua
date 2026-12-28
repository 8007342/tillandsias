#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2705-s9pv
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-plan-rebuild-remedy.lua — litmus:stale-plan-binary-remedy-names-the-host-rebuild.
-- The plan-only lane's STALE refusal names the rebuild THIS host can run.
-- Each arm builds a PATH of stubs, so the host's own tools never decide it.
--
--   1 TOOLBOX  cargo but no linker, and a tillandsias-builder toolbox -> the
--              with-tillandsias-builder.sh line (yoga's host)
--   2 CARGO    cargo and cc, no toolbox -> plain cargo
--   3 WSL      /proc/version names Microsoft -> the WSL builder line
--   4 NONE     nothing can build -> could-not-run (exit 3), never a line that fails
--   5 STALE    the hook's own _lane_stale_remedy, given a STALE copy of the plan
--              binary (back-dated beside a newer crate file), prints the REMEDY
--              and the TILLANDSIAS_PLAN_BIN line to push with
--
-- Usage: tillandsias-plan script run scripts/lua/test-plan-rebuild-remedy.lua
-- Verdict: ok:plan-rebuild-remedy-fixture:<n> arms | violation:plan-rebuild-remedy-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("plan-rebuild-remedy-fixture")
local ROOT = fixture.repo_root()
local PLAN = fixture.named_plan_binary() or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if PLAN == nil or PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash") or "/bin/bash"
local S = T:scratch("stubs")

-- a PATH directory holding exactly the named stub tools (and bash, for the stubs)
local function stubdir(name, tools)
    local d = S.rel .. "/" .. name
    fs.mkdir(d)
    T:must{ "ln", "-sf", BASH, S.abs .. "/" .. name .. "/bash" }
    for tool, body in pairs(tools) do
        fs.write(d .. "/" .. tool, "#!" .. BASH .. "\n" .. body .. "\n")
        T:must{ "chmod", "+x", S.abs .. "/" .. name .. "/" .. tool }
    end
    return S.abs .. "/" .. name
end
local function remedy(path, procv)
    local e = { PATH = path, HOME = env.get("HOME") }
    if procv then e.TILLANDSIAS_REMEDY_PROC_VERSION = procv end
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/plan-rebuild-remedy.lua", "--", "--target", "/T",
        cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_REMEDY_PROC_VERSION" } }
    return r.stdout or "", r.code
end
local function has(s, w) return s:find(w, 1, true) ~= nil end
local TOOLBOX = 'if [ "$1" = list ]; then echo "CONTAINER ID  CONTAINER NAME  CREATED"; echo "abc  tillandsias-builder  1 day ago"; fi'

local o, c = remedy(stubdir("toolbox", { cargo = "exit 0", toolbox = TOOLBOX }))
T:arm("1 TOOLBOX: no host linker + a builder toolbox is the with-tillandsias-builder.sh rebuild",
    c == 0 and has(o, "REMEDY: bash scripts/with-tillandsias-builder.sh cargo build --release -p tillandsias-plan")
    and has(o, "TILLANDSIAS_PLAN_BIN=/T/release/tillandsias-plan") and has(o, "ok:plan-rebuild-remedy:toolbox"), o)

o, c = remedy(stubdir("cargo", { cargo = "exit 0", cc = "exit 0" }))
T:arm("2 CARGO: cargo and cc with no toolbox is the plain cargo rebuild",
    c == 0 and has(o, "REMEDY: cargo build --release -p tillandsias-plan &&") and has(o, "ok:plan-rebuild-remedy:cargo"), o)

fs.write(S.rel .. "/procv", "Linux version 5.15.167.4-microsoft-standard-WSL2\n")
o, c = remedy(stubdir("wsl", { cargo = "exit 0", cc = "exit 0" }), S.abs .. "/procv")
T:arm("3 WSL: /proc/version naming Microsoft is the WSL builder rebuild",
    c == 0 and has(o, "REMEDY: bash scripts/with-wsl2-builder.sh cargo build") and has(o, "ok:plan-rebuild-remedy:wsl"), o)

o, c = remedy(stubdir("none", {}))
T:arm("4 NONE: nothing that can build is could-not-run (exit 3), never a line that would fail",
    c == 3 and has(o, "could-not-run:plan-rebuild-remedy:no-toolchain") and not has(o, "REMEDY: cargo"), "rc=" .. tostring(c) .. " " .. o)

-- 5 STALE: the hook's own function, run against a back-dated copy of the plan binary.
local hook = fs.read("scripts/hooks/pre-push-local-gate.sh")
local fn = hook:match("\n(_lane_stale_remedy%(%) {.-\n})\n")
if not fn then
    T:arm("5 STALE: the hook defines _lane_stale_remedy", false, "no _lane_stale_remedy() { ... } block in the hook")
else
    local STALE = S.abs .. "/stale-plan"
    T:must{ "cp", PLAN, STALE }
    T:must{ "touch", "-d", "2001-01-01T00:00:00Z", STALE }
    fs.write(S.rel .. "/run5.sh", fn .. '\n_lane_stale_remedy "$1" "$2"\n')
    local SD = stubdir("stale", { cargo = "exit 0", toolbox = TOOLBOX })
    T:must{ "ln", "-sf", fixture.which("grep") or "/usr/bin/grep", SD .. "/grep" }
    local r = T:run{ BASH, S.abs .. "/run5.sh", STALE, "/T5", cwd = ROOT,
        env = { PATH = SD, HOME = env.get("HOME") } }
    local err = r.stderr or ""
    T:arm("5 STALE: given a stale binary, the hook prints the host's REMEDY and the binary to push with",
        r.code == 0 and has(err, "  REMEDY: bash scripts/with-tillandsias-builder.sh cargo build --release -p tillandsias-plan")
        and has(err, "TILLANDSIAS_PLAN_BIN=/T5/release/tillandsias-plan git push"), "rc=" .. tostring(r.code) .. " " .. err)
end

T:finish()
