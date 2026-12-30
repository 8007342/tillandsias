#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:791-swxt, order:1247-cam7, order:2623-f35p
-- @env PATH
--
-- test-clamp-ca-material.lua — scripts/lua/clamp-ca-material.lua over scratch CA
-- directories (TILLANDSIAS_CA_DIR), never the host's. The .sh's --selftest
-- cases, plus the symlinked-key case (2623-f35p) that the .sh got wrong: a key
-- that is a symlink to a 0600 target is clamped, so --check is clean and --fix
-- changes nothing.
--
-- Verdict: ok:clamp-ca-material:<n> arms | violation:clamp-ca-material:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("clamp-ca-material")
local PLAN = fixture.plan_binary()
local ROOT = fixture.repo_root()
local SUBJECT = "scripts/lua/clamp-ca-material.lua"

local function run(dir, mode, extra_env)
    local a = { PLAN, "script", "run", SUBJECT, "--", mode }
    local e = { TILLANDSIAS_CA_DIR = dir }
    for k, v in pairs(extra_env or {}) do e[k] = v end
    a.cwd = ROOT; a.env = e; a.env_unset = { "TILLANDSIAS_SCRIPT_*" }; a.timeout_ms = 30000
    local r = T:run(a)
    return r.code, text.trim(((r.stdout or "") .. "\n"):match("^([^\n]*)\n")), r.stderr or ""
end
-- GNU stat first, BSD stat (darwin) second, as the subject and
-- test-command-policy-consent.lua do (2611-bsdp: a bare `stat -c` is red on darwin).
local function stat_fmt(gnu, bsd, p)
    local r = T:run{ "stat", "-L", "-c", gnu, p }
    if r.code ~= 0 then r = T:run{ "stat", "-L", "-f", bsd, p } end
    return text.trim(r.stdout or "")
end
local function mode_of(p) return stat_fmt("%a", "%Lp", p) end
local function ca(tag, dirmode, files)
    local d = T:scratch(tag).abs .. "/ca"
    T:must{ "mkdir", "-p", d }
    for name, m in pairs(files) do
        T:must{ "touch", d .. "/" .. name }
        T:must{ "chmod", m, d .. "/" .. name }
    end
    T:must{ "chmod", dirmode, d }
    return d
end

-- 1-5: a pre-fix host — world-readable key, traversable dir.
local d = ca("prefix", "755", { ["intermediate.key"] = "644", ["intermediate.crt"] = "644" })
local c, s, e = run(d, "--check")
T:arm("1 --check rejects a world-readable key", c == 1 and s:find("^violation:ca%-material:") ~= nil, s)
T:arm("1 the --check violation says why and names the fix run", e:find("  why: ", 1, true) and e:find("  remedy: ", 1, true)
    and e:find("clamp-ca-material", 1, true), e)
-- 2974-q53a: Git for Windows ignores chmod, so nothing there can be clamped or read back.
local MODES = fixture.keeps_modes()
if not MODES then out.line("skip: 2 3 4 6 this host keeps no file modes (Windows)") end
if MODES then
c, s = run(d, "--fix")
T:arm("2 --fix reports a clamp and leaves dir 700, key 600", c == 0 and s == "ok:ca-material:clamped:2"
    and mode_of(d) == "700" and mode_of(d .. "/intermediate.key") == "600", s .. " dir=" .. mode_of(d))
T:arm("3 the public cert is left alone", mode_of(d .. "/intermediate.crt") == "644", mode_of(d .. "/intermediate.crt"))
c, s = run(d, "--fix")
T:arm("4 idempotent: a second run is already-clamped", s == "ok:ca-material:already-clamped", s)
c, s = run(d, "--check")
T:arm("4 and --check, the remedy executed, is clean", c == 0 and s == "ok:ca-material:already-clamped", s)
end

c, s = run(T:scratch("none").abs .. "/nope", "--fix")
T:arm("5 an absent dir is not a violation", c == 0 and s == "ok:ca-material:absent", s)

-- 6: the key is a SYMLINK to a 0600 target (the live layout since the keys
-- moved to $XDG_RUNTIME_DIR). The link's own mode is 777; the .sh read that.
if MODES then
local keys = T:scratch("keys").abs
T:must{ "touch", keys .. "/intermediate.key" }
T:must{ "chmod", "600", keys .. "/intermediate.key" }
local l = ca("link", "700", {})
T:must{ "ln", "-s", keys .. "/intermediate.key", l .. "/intermediate.key" }
c, s = run(l, "--check")
T:arm("6 a symlinked key with a 0600 target passes --check (2623-f35p)", c == 0 and s == "ok:ca-material:already-clamped", s)
c, s = run(l, "--fix")
T:arm("6 and --fix changes nothing, rather than reporting clamped every run", c == 0 and s == "ok:ca-material:already-clamped", s)
T:must{ "chmod", "644", keys .. "/intermediate.key" }
c, s = run(l, "--fix")
T:arm("6 CONTROL a symlinked key with a 0644 target is clamped through the link", s == "ok:ca-material:clamped:1"
    and mode_of(keys .. "/intermediate.key") == "600", s)
end

-- 7: cannot chmod. A fake chmod first on PATH fails as EPERM does; the remedy
-- names the owner and podman unshare. With the real chmod back, it clears.
local BIN = T:scratch("bin")
local bin = BIN.abs
fs.write(BIN.rel .. "/chmod", "#!/bin/sh\nexit 1\n")
T:must{ "/bin/chmod", "+x", bin .. "/chmod" }
local d3 = ca("ca3", "755", { ["intermediate.key"] = "644" })
local owner = stat_fmt("%U", "%Su", d3)
c, s, e = run(d3, "--fix", { PATH = bin .. ":" .. (env.get("PATH") or "/usr/bin:/bin") })
T:arm("7 cannot chmod: a violation naming the path, with the owner and a podman unshare remedy",
    c == 1 and s == "violation:ca-material:cannot chmod " .. d3 and e:find(owner, 1, true)
        and e:find("podman unshare chmod 700", 1, true), s .. " | " .. e)
c, s = run(d3, "--fix")
T:arm("7 as the owner, the clamp clears it", s == "ok:ca-material:clamped:2", s)

T:finish()
