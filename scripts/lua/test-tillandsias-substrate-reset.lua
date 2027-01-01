#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2679-v7nr
-- @env PATH HOME
--
-- test-tillandsias-substrate-reset.lua — hermetic arms for the scoped §2 wipe.
-- A fake podman (TILLANDSIAS_PODMAN_BIN) answers a fixed store, so nothing here
-- touches the real one. The store holds:
--   tillandsias-builder  toolbox-labelled, tillandsias- NAMED (the v56.12.6.1 victim)
--   lane-worker          not tillandsias- named, but labelled tillandsias.lane
--   tillandsias-vault    named, unlabelled
--   unrelated-db         neither (negative control: must never be planned)
-- Arms:
--   1 dry-run does not list tillandsias-builder, and names it as a toolbox keep
--   2 dry-run lists lane-worker (by label) and tillandsias-vault (by prefix)
--   3 negative control: unrelated-db is not listed; the image the toolbox runs is kept
--   4 negative control: --verify on this store must FAIL (exit 1) — the plan really is present
--   5 --apply sends rm for owned objects only; no rm call names the toolbox or unrelated-db
--   6 a mutant store with no toolbox label DOES plan tillandsias-builder (the label is what saves it)

local NAME = "tillandsias-substrate-reset"
local SH = require("common.fixture").posix_shell()
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local pb = proc.run({ argv = { SH, "-s" }, stdin = ". scripts/plan-binary-probe.sh && resolve_plan_binary\n", timeout_ms = 30000 })
local PLAN = text.trim(pb.stdout or "")
if PLAN == "" then verdict.could_not_run(NAME, "no tillandsias-plan binary") end

local REL = "target/plan-scratch/v7nr" .. tostring(math.random(1000, 9999))
fs.mkdir(REL)
local DIR = ROOT .. "/" .. REL

local function store(toolbox_label)
    local lbl = toolbox_label and '"com.github.containers.toolbox":"true"' or '"x":"y"'
    return table.concat({
        "#!/bin/sh",
        'case "$1 $2" in',
        "  'ps -a') printf '%s' '[" ..
            '{"Id":"c1","Names":["tillandsias-builder"],"ImageID":"tbx","Labels":{' .. lbl .. '}},' ..
            '{"Id":"c2","Names":["lane-worker"],"ImageID":"i2","Labels":{"tillandsias.lane":"a"}},' ..
            '{"Id":"c3","Names":["tillandsias-vault"],"ImageID":"i3","Labels":null},' ..
            '{"Id":"c4","Names":["unrelated-db"],"ImageID":"i4","Labels":{"app":"db"}}' .. "]' ;;",
        "  'images --format') printf '%s' '[" ..
            '{"Id":"tbx","Names":["localhost/tillandsias-builder-toolbox:v0.0.0-fixture"]},' ..
            '{"Id":"i3","Names":["localhost/tillandsias-vault:v0.0.0-fixture"]},' ..
            '{"Id":"i4","Names":["docker.io/library/postgres:16"]}' .. "]' ;;",
        "  'volume ls') printf '%s' '[{\"Name\":\"tillandsias-forge-cache\"},{\"Name\":\"pgdata\"}]' ;;",
        "  'network ls') printf '%s' '[{\"Name\":\"tillandsias-enclave\"},{\"Name\":\"podman\"}]' ;;",
        "  'secret ls') printf '%s' '[]' ;;",
        '  *) echo "$*" >> "' .. DIR .. '/rm.log" ;;',
        "esac",
        "",
    }, "\n")
end

local function run(mode, toolbox_label)
    fs.write(REL .. "/podman", store(toolbox_label))
    proc.run({ argv = { "chmod", "+x", DIR .. "/podman" }, timeout_ms = 10000 })
    return proc.run({
        argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/tillandsias-substrate-reset.lua", "--", mode },
        env = { TILLANDSIAS_PODMAN_BIN = DIR .. "/podman", PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "/tmp" },
        timeout_ms = 120000,
    })
end

local fails, arms = {}, 0
local function check(cond, why) arms = arms + 1; if not cond then fails[#fails + 1] = why end end
local function has(s, p) return (s or ""):find(p, 1, true) ~= nil end

local d = run("--dry-run", true)
local out = d.stdout or ""
check(d.code == 0 and not has(out, "would-remove container tillandsias-builder")
    and has(out, "keep container tillandsias-builder toolbox-label"), "1:toolbox-listed-or-not-kept")
check(has(out, "would-remove container lane-worker") and has(out, "would-remove container tillandsias-vault"),
    "2:owned-container-not-listed")
check(not has(out, "unrelated-db") and not has(out, "pgdata") and not has(out, "postgres")
    and not has(out, "would-remove image localhost/tillandsias-builder-toolbox"), "3:negative-control-listed")
local v = run("--verify", true)
check(v.code == 1 and has(v.stdout, "violation:substrate-reset:verify:remaining="), "4:verify-must-fail-when-plan-present")
run("--apply", true)
local log = fs.exists(REL .. "/rm.log") and fs.read(REL .. "/rm.log") or ""
check(has(log, "rm -f -v c2") and has(log, "rm -f -v c3") and has(log, "network rm -f tillandsias-enclave")
    and not has(log, " c1") and not has(log, " c4") and not has(log, "pgdata"), "5:apply-touched-the-wrong-objects")
local m = run("--dry-run", false)
check(has(m.stdout, "would-remove container tillandsias-builder"), "6:mutant-without-label-not-planned")

proc.run({ argv = { "rm", "-rf", DIR }, timeout_ms = 30000 })
if #fails > 0 then
    verdict.emit("violation:" .. NAME .. ":" .. table.concat(fails, ","), 1, out)
end
verdict.emit(string.format("ok:%s:%d arms", NAME, arms), 0)
