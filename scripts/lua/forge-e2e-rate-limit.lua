#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_E2E_RATE_WINDOW_S TILLANDSIAS_E2E_RATE_DIR TILLANDSIAS_E2E_FORCE
-- @trace spec:meta-orchestration
--
-- forge-e2e-rate-limit.lua — host-side rate limiter for token-expensive
-- in-forge agent e2e runs (operator directive, 2026-07-11). Ported from
-- scripts/forge-e2e-rate-limit.sh (deleted with this port).
--
-- WHY: every --ci-full post-build phase (and every retry of the destructive
-- gate pipeline) launched a FULL /meta-orchestration cycle inside the forge.
-- Overnight loops ran that pipeline several times, sometimes killing the
-- in-forge agent at the step budget — burning provider tokens on work that was
-- then discarded, and tripping provider rate limits that then masqueraded as
-- forge-lane outages. The full-meta e2e (class `full-meta` — there is no class
-- named "full-cycle"; a check against an unrecorded class name ALWAYS allows,
-- see 2026-08-16 finding) is allowed at most once per WINDOW per host; all
-- other runs must downgrade to the cheap smoke prompt (see
-- skills/meta-orchestration/SKILL.md "Smoke Mode").
--
-- Usage (callers go through e2e_rate_limit in scripts/lib-e2e-mode.sh):
--   tillandsias-plan script run scripts/lua/forge-e2e-rate-limit.lua -- check  <class>   # exit 0 allow, 3 limited
--   tillandsias-plan script run scripts/lua/forge-e2e-rate-limit.lua -- record <class>   # stamp a run now
--   tillandsias-plan script run scripts/lua/forge-e2e-rate-limit.lua -- status <class>   # like check, always exit 0
--
-- Classes are lowercase kebab slugs; the canonical one is `full-meta`.
--
-- Output grammar (exactly one line; changed from the .sh's allow:/limited:/
-- recorded:, which the runner does not accept, by coordinator ruling 2026-12-07):
--   ok:forge-e2e-rate-limit:allow:<class>                    exit 0
--   blocked:forge-e2e-rate-limit:limited:<class>:<n>s        exit 3 (check) | 0 (status)
--   ok:forge-e2e-rate-limit:recorded:<class>                 exit 0
--   refused:forge-e2e-rate-limit:usage                       exit 2
--   could-not-run:forge-e2e-rate-limit:<why>                 exit 3
--
-- Env:
--   TILLANDSIAS_E2E_RATE_WINDOW_S  override window (default 14400 = 4h)
--   TILLANDSIAS_E2E_RATE_DIR       override the stamp directory (fixtures)
--   TILLANDSIAS_E2E_FORCE=1        operator escape hatch: check always allows.
--                                  Using it in automation is itself a finding.
--
-- Stamps live under ~/.cache/tillandsias/e2e-rate-limit/ — host-persistent,
-- survives `podman system reset`. They are outside the repo, where fs.write
-- cannot reach, so they are read with cat and written with tee.

local P = "forge-e2e-rate-limit"
local mode, class = arg[1], arg[2]
if arg[3] or not (mode == "check" or mode == "record" or mode == "status")
    or not class or class == "" or class:find("[^a-z0-9-]") then
    verdict.emit("refused:" .. P .. ":usage — usage: forge-e2e-rate-limit.lua (check|record|status) <class>", 2)
end

local window = tonumber(env.get("TILLANDSIAS_E2E_RATE_WINDOW_S") or "") or 14400
local dir = env.get("TILLANDSIAS_E2E_RATE_DIR")
if not dir or dir == "" then
    local home = env.get("HOME")
    if not home or home == "" then verdict.emit("could-not-run:" .. P .. ":no-HOME", 3) end
    dir = home .. "/.cache/tillandsias/e2e-rate-limit"
end
local stamp = dir .. "/" .. class .. ".stamp"

local d = proc.run{ argv = { "date", "+%s" }, timeout_ms = 10000 }
local now = tonumber(text.trim(d.stdout or ""))
if not now then verdict.emit("could-not-run:" .. P .. ":no-clock", 3) end

if mode == "record" then
    local m = proc.run{ argv = { "mkdir", "-p", dir }, timeout_ms = 10000 }
    local w = proc.run{ argv = { "tee", stamp }, stdin = now .. "\n", timeout_ms = 10000 }
    if m.code ~= 0 or w.code ~= 0 then verdict.emit("could-not-run:" .. P .. ":cannot-write:" .. stamp, 3) end
    verdict.emit("ok:" .. P .. ":recorded:" .. class, 0)
end

local last = 0
local c = proc.run{ argv = { "cat", stamp }, timeout_ms = 10000 }
if c.code == 0 then
    local t = text.trim(c.stdout or "")
    if t:match("^%d+$") then last = tonumber(t) end
end
local age = now - last
if env.get("TILLANDSIAS_E2E_FORCE") == "1" or age >= window then
    verdict.emit("ok:" .. P .. ":allow:" .. class, 0)
end
verdict.emit("blocked:" .. P .. ":limited:" .. class .. ":" .. (window - age) .. "s", mode == "status" and 0 or 3)
