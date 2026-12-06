-- @trace spec:ci-release, order:2628-5u4f
--
-- test-resolve-smoke-release.lua — scripts/lua/resolve-smoke-release.lua with a
-- stub gh (TILLANDSIAS_GH). Hermetic: nothing touches GitHub. Replaces the
-- source-string greps litmus:smoke-release-channel-shape used to pin the .sh
-- (the 2026-08-23 freshness gap: they constrained text, not behaviour).
--
--   1 DEFAULT    no argument resolves the daily channel
--   2 HIGHEST    daily picks the highest well-formed tag, whatever the API order,
--                and numerically (v0.4.260817.10 beats v0.4.260817.9)
--   3 JUNK       a malformed tag (vv0.9.9.9) never wins
--   4 STABLE     stable asks releases/latest, not the list, and differs from daily
--   5 NONE       no release at all -> blocked:smoke-release:no-release, exit 1
--   6 MALFORMED  a malformed stable tag is refused, not passed to the installer
--   7 BAD        an unknown channel -> refused:smoke-release:bad-channel, exit 2
--   8 GH-FAILED  gh failing is no-release, never a guessed tag
--
-- Verdict: ok:resolve-smoke-release:<n> arms | violation:resolve-smoke-release:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("resolve-smoke-release")
local PLAN = fixture.plan_binary()
local ROOT = fixture.repo_root()
local SUBJECT = "scripts/lua/resolve-smoke-release.lua"
local W = T:scratch("gh")
-- The stub records its argv and answers from per-endpoint files.
fs.write(W.rel .. "/gh", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"" .. W.abs .. "/argv\"\n"
    .. "case \"$*\" in *releases/latest*) f=latest ;; *) f=list ;; esac\n"
    .. "cat \"" .. W.abs .. "/$f\" 2>/dev/null\nexit \"$(cat \"" .. W.abs .. "/rc\")\"\n")
T:must{ "chmod", "+x", W.abs .. "/gh" }

local function world(list, latest, rc)
    fs.write(W.rel .. "/list", list); fs.write(W.rel .. "/latest", latest)
    fs.write(W.rel .. "/rc", tostring(rc or 0)); fs.write(W.rel .. "/argv", "")
end
local function run(...)
    local a = { PLAN, "script", "run", SUBJECT, "--" }
    for _, x in ipairs{ ... } do a[#a + 1] = x end
    a.cwd = ROOT; a.env = { TILLANDSIAS_GH = W.abs .. "/gh", TILLANDSIAS_REPO = "o/r" }
    a.env_unset = { "TILLANDSIAS_SCRIPT_*" }; a.timeout_ms = 30000
    local r = T:run(a)
    local last = ""
    for l in (r.stdout or ""):gmatch("[^\n]+") do last = l end
    return r.code, last
end
local B = "https://github.com/o/r/releases/download/"

world("v0.4.260817.9\nv0.4.260817.10\nvv0.9.9.9\nv0.4.260810.1\n", "v0.4.260810.1\n")
local c, s = run()
T:arm("1 DEFAULT no argument resolves daily", c == 0 and s:find("^ok:smoke%-release:channel:daily ") ~= nil, s)
T:arm("2 HIGHEST daily picks v0.4.260817.10 numerically, regardless of API order",
    s == "ok:smoke-release:channel:daily tag:v0.4.260817.10 base:" .. B .. "v0.4.260817.10", s)
world("vv0.9.9.9\nv0.4.260817.1\n", "")
c, s = run("daily")
T:arm("3 JUNK a malformed tag never wins", c == 0 and s:find(" tag:v0.4.260817.1 ", 1, true) ~= nil, s)
world("v0.4.260817.1\n", "v0.4.260810.1\n")
c, s = run("stable")
local argv = fs.read(W.rel .. "/argv") or ""
T:arm("4 STABLE asks releases/latest and answers it, not the daily",
    c == 0 and s == "ok:smoke-release:channel:stable tag:v0.4.260810.1 base:" .. B .. "v0.4.260810.1"
        and text.contains(argv, "repos/o/r/releases/latest"), s .. " | " .. argv)
world("", "null\n")
c, s = run("stable")
T:arm("5 NONE no release -> blocked no-release, exit 1", c == 1 and s == "blocked:smoke-release:no-release:stable", c .. " " .. s)
world("", "vv0.9.9.9\n")
c, s = run("stable")
T:arm("6 MALFORMED a malformed stable tag is refused", c == 1 and s == "blocked:smoke-release:no-release:stable", c .. " " .. s)
c, s = run("bogus")
T:arm("7 BAD an unknown channel is refused, not defaulted", c == 2 and s == "refused:smoke-release:bad-channel:bogus", c .. " " .. s)
world("v0.4.260817.1\n", "v0.4.260810.1\n", 1)
c, s = run("daily")
T:arm("8 GH-FAILED gh failing is no-release, never a guessed tag", c == 1 and s == "blocked:smoke-release:no-release:daily", c .. " " .. s)
T:finish()
