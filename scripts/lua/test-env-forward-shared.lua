#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:891-5shq, order:2312-d2gf, order:2704-4iuv
--
-- test-env-forward-shared.lua — the TILLANDSIAS_* namespace forward has ONE
-- implementation (scripts/lib-env-forward.sh), does not manufacture values, and
-- is not re-implemented per boundary. Ported from the .sh (2312-d2gf).
--
-- Neither `toolbox run` nor `wsl.exe` forwards the caller's environment, so each
-- TILLANDSIAS_* flag died silently at a dispatch. The toolbox boundary was
-- fixed, then the WSL one got its own copy of the same four lines: a third could
-- diverge silently the same way.
--
--   1 a set flag is carried
--   2 NEGATIVE CONTROL an unset flag is not manufactured ("forwards correctly"
--     and "exports everything" differ only here); an EMPTY-but-set one crosses
--   3 a value survives verbatim and is data, not a command (the fragment is
--     evaluated by a remote shell)
--   4 both dispatches reach the shared helper and neither rolls its own loop
--   5 arm 4's detector reds on a re-introduced copy
--   6 the toolbox dispatch carries LITMUS_* too, and the namespace forward
--     manufactures nothing (2704-4iuv)
--
-- Verdict: ok:env-forward-shared:12 arm(s) | violation:env-forward-shared:<n> arm(s) failed

local fixture = require "common.fixture"
local T = fixture.new("env-forward-shared")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local W = T:scratch()

-- The caller's own TILLANDSIAS_* names are dropped, so only the four below (and
-- never NEVER_SET) can be in the fragment.
fs.write(W.rel .. "/near.sh", '. "$1"\nexport TILLANDSIAS_FIXTURE_SET=1 TILLANDSIAS_FIXTURE_EMPTY=\n'
    .. "export TILLANDSIAS_FIXTURE_TRICKY='a b; touch pwned'\ntillandsias_env_forward_prefix\n")
local near = T:run{ SH, W.abs .. "/near.sh", ROOT .. "/scripts/lib-env-forward.sh", cwd = W.abs,
    env_unset = { "TILLANDSIAS_*" }, timeout_ms = 20000 }
local frag = near.stdout or ""
local function has(s, w) return s:find(w, 1, true) ~= nil end
T:arm("1 a set flag is carried", near.code == 0 and has(frag, "TILLANDSIAS_FIXTURE_SET=1"), frag .. (near.stderr or ""))
T:arm("2 NEGATIVE CONTROL an unset flag is not manufactured", near.code == 0 and not has(frag, "TILLANDSIAS_FIXTURE_NEVER_SET"), frag)
T:arm("2 an empty-but-SET flag still crosses", has(frag, "TILLANDSIAS_FIXTURE_EMPTY="), frag)

-- The far side: a fresh shell that evaluates the fragment.
fs.write(W.rel .. "/far.sh", frag .. 'printf "%s" "$TILLANDSIAS_FIXTURE_TRICKY"\n')
local far = T:run{ SH, W.abs .. "/far.sh", cwd = W.abs, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 20000 }
T:arm("3 the value survives verbatim", far.stdout == "a b; touch pwned", "[" .. tostring(far.stdout) .. "]")
T:arm("3 the value is data, not a command", far.code == 0 and not fs.exists(W.rel .. "/pwned"), "rc=" .. tostring(far.code))

local function rolls_own(s) return s:find("compgen %-v%s*|%s*grep") ~= nil end
local wsl = ""
for _, d in ipairs({ "with-wsl2-builder.sh", "with-tillandsias-builder.sh" }) do
    local s = fs.read("scripts/" .. d)
    if d == "with-wsl2-builder.sh" then wsl = s end
    T:arm("4 " .. d .. " uses the shared helper", has(s, "lib-env-forward.sh"), "no lib-env-forward.sh in it")
    T:arm("4 " .. d .. " does not roll its own", not rolls_own(s), "a compgen loop")
end
T:arm("5 CONTROL the detector catches a re-introduced copy", rolls_own(wsl
    .. '\n_MINE=""\nwhile IFS= read -r v; do _MINE="${_MINE}export $v=${!v}; "; done < <(compgen -v | grep \'^TILLANDSIAS_\')\n'), "not caught")

-- 6 (2704-4iuv): the toolbox dispatch carries LITMUS_* as well. yoga's
-- LITMUS_DECIDE_NO_CACHE=1 died at this boundary and litmus-decide replayed a
-- cache hit. The helper forwards a named namespace and manufactures nothing
-- in it; the toolbox wrapper asks for LITMUS_.
fs.write(W.rel .. "/near6.sh", '. "$1"\nexport LITMUS_FIXTURE_SET=1\ntillandsias_env_forward_prefix LITMUS_\n')
local n6 = T:run{ SH, W.abs .. "/near6.sh", ROOT .. "/scripts/lib-env-forward.sh", cwd = W.abs,
    env_unset = { "LITMUS_*" }, timeout_ms = 20000 }
local f6 = n6.stdout or ""
T:arm("6 the LITMUS_ namespace is carried, and nothing outside it", n6.code == 0 and has(f6, "LITMUS_FIXTURE_SET=1")
    and not has(f6, "TILLANDSIAS_") and not has(f6, "LITMUS_FIXTURE_NEVER_SET"), f6)
local okb, tb = pcall(fs.read, "scripts/with-tillandsias-builder.sh")
T:arm("6 the toolbox dispatch forwards LITMUS_* (with-tillandsias-builder.sh)",
    okb and tb and tb:find("tillandsias_env_forward_prefix LITMUS_", 1, true) ~= nil, "no LITMUS_ forward in the toolbox wrapper")

T:finish({ ok = function(n) return "ok:env-forward-shared:" .. n .. " arm(s)" end,
    fail = function(n) return "violation:env-forward-shared:" .. n .. " arm(s) failed" end })
