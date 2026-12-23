#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2629-ckw5, spec:ci-release
-- @env PATH HOME
--
-- test-smoke-release-resolved.lua — order 2629-ckw5. 66d615e3f (order 380)
-- deleted the resolve line from step 2 of skills/smoke-curl-install-and-test-e2e,
-- and for three months nothing set SMOKE_TAG or SMOKE_BASE. With the tag empty,
-- the §1 version check `grep -qE "(^|[^0-9.])${SMOKE_TAG#v}([^0-9.]|$)"`
-- passes for ANY installed version.
--
-- This fixture EXTRACTS the runbook's own bash blocks (as 2598-5zid does), so
-- what it tests is what operators paste, and runs them with a stub gh on PATH.
--
--   1 the runbook carries the step-2 resolve block and the guarded Linux version check
--   2 RED-FIRST CONTROL the old check alone, SMOKE_TAG unset, passes on a WRONG version
--   3 the guarded check refuses an unset tag (exit 2), on the same wrong version
--   4 daily resolves the numerically highest well-formed tag (10 beats 9; junk never wins) and its base
--   5 stable resolves releases/latest, not the list
--   6 no release resolved -> exit 2, nothing exported
--   7 an unknown channel -> exit 2
--   8 resolved tag + the guarded check: the right version passes, a wrong one fails
--
-- GRAMMAR ok:smoke-release-resolved:<n> arms | violation:smoke-release-resolved:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("smoke-release-resolved")
local SH = fixture.posix_shell()
local RUNBOOK = "skills/smoke-curl-install-and-test-e2e/SKILL.md"
local rb = fs.read(RUNBOOK) or ""

local function dedent(body)
    local indent = body:match("^(%s*)") or ""
    local out = {}
    for l in (body .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = (l:sub(1, #indent) == indent) and l:sub(#indent + 1) or l
    end
    return table.concat(out, "\n") .. "\n"
end
local RESOLVE, CHECK
for body in rb:gmatch("```bash\n(.-)\n%s*```") do
    if not RESOLVE and body:find('SMOKE_CHANNEL="${SMOKE_CHANNEL:-daily}"', 1, true) then RESOLVE = dedent(body) end
end
-- The Linux version check: the guard line and the bounded grep that follows it.
local guard, grep_line = rb:match('\n(test %-n "%${SMOKE_TAG#v}" || {[^\n]*ANY version[^\n]*)\n(grep %-qE "%(%^|%[%^0%-9%.%]%)%${SMOKE_TAG#v}[^\n]*01%-version%.txt)\n')
if guard then CHECK = guard .. "\n" .. grep_line .. "\n" end
T:arm("1 the runbook carries the resolve block and the guarded version check", RESOLVE ~= nil and CHECK ~= nil,
    "resolve=" .. tostring(RESOLVE ~= nil) .. " check=" .. tostring(CHECK ~= nil))
if not (RESOLVE and CHECK) then T:finish() end

local W = T:scratch("w")
T:must{ "mkdir", "-p", W.abs .. "/bin", W.abs .. "/target/smoke-e2e" }
fs.write(W.rel .. "/bin/gh", "#!/bin/sh\ncase \"$*\" in *releases/latest*) cat \"" .. W.abs .. "/latest\" ;; *) cat \"" .. W.abs .. "/list\" ;; esac\n")
T:must{ "chmod", "+x", W.abs .. "/bin/gh" }
local PATHV = W.abs .. "/bin:" .. (env.get("PATH") or "/usr/bin:/bin")

local function sh(body, vars)
    local e = { PATH = PATHV, HOME = W.abs }
    for k, v in pairs(vars or {}) do e[k] = v end
    local r = T:run{ SH, "-s", cwd = W.abs, env = e, stdin = body, timeout_ms = 30000 }
    return r.code, r.stdout or ""
end
local function version(v) fs.write(W.rel .. "/target/smoke-e2e/01-version.txt", "Tillandsias " .. v .. "\n") end
-- resolve, then print what it exported (only reached when the block did not exit)
local function resolve(list, latest, channel)
    fs.write(W.rel .. "/list", list); fs.write(W.rel .. "/latest", latest)
    return sh(RESOLVE .. 'echo "TAG=$SMOKE_TAG BASE=$SMOKE_BASE"\n', { SMOKE_CHANNEL = channel })
end

version("v0.4.260101.1")
local c = sh(grep_line .. "\n")
T:arm("2 RED-FIRST CONTROL the old check with SMOKE_TAG unset passes on a wrong version", c == 0, "rc=" .. c)
c = sh(CHECK)
T:arm("3 the guarded check refuses an unset tag", c == 2, "rc=" .. c)

local B = "https://github.com/8007342/tillandsias/releases/download/"
local o
c, o = resolve("v0.4.260817.9\nv0.4.260817.10\nvv0.9.9.9\nv0.4.260810.1\n", "v0.4.260810.1\n", nil)
T:arm("4 daily resolves v0.4.260817.10 and its base", c == 0 and o:find("TAG=v0.4.260817.10 BASE=" .. B .. "v0.4.260817.10", 1, true) ~= nil, o)
c, o = resolve("v0.4.260817.10\n", "v0.4.260810.1\n", "stable")
T:arm("5 stable resolves releases/latest", c == 0 and o:find("TAG=v0.4.260810.1 ", 1, true) ~= nil, o)
c, o = resolve("", "", "daily")
T:arm("6 no release resolved -> exit 2, nothing exported", c == 2 and not o:find("TAG=", 1, true), "rc=" .. c .. " " .. o)
c, o = resolve("v0.4.260817.10\n", "", "nightly")
T:arm("7 an unknown channel -> exit 2", c == 2, "rc=" .. c .. " " .. o)

version("v0.4.260817.10")
local ok_rc = sh(CHECK, { SMOKE_TAG = "v0.4.260817.10" })
version("v0.4.260817.1")
local bad_rc = sh(CHECK, { SMOKE_TAG = "v0.4.260817.10" })
T:arm("8 with a resolved tag: the right version passes, a wrong one fails", ok_rc == 0 and bad_rc == 1,
    "right=" .. ok_rc .. " wrong=" .. bad_rc)
T:finish()
