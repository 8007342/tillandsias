#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1286-4437, order:2469-qigv
-- inputs: crates/tillandsias-headless/src/main.rs crates/tillandsias-plan/src/command_policy.rs
--
-- test-reset-flags-are-accepted.lua — THE FLAG IS ACCEPTED AT RUNTIME, not merely mentioned
-- in the source. Ported from the .sh of the same name (2469-qigv); same four arms.
--
-- WHY (1286-4437). v56.9.20.1 shipped with `--reset-state` parsed, dispatched, documented in
-- usage and --help, and ABSENT from main.rs's `known_flags` allow-list, which exits 2 before
-- either dispatch is reached; every Linux curl-install of that release failed with
-- "Unsupported option: --reset-state". The litmus arm meant to prove the contract COUNTED
-- mentions of the flag in main.rs (12, >= 4) and passed on a binary that refused it.
--
--   1 RUNTIME  `tillandsias --reset-guest` under TILLANDSIAS_DESTRUCTIVE_RESET_OK=0 gets past
--              the allow-list, reaches its dispatch (which refuses naming the opt-out and
--              destroys nothing) and does not exit 2. --reset-state is NOT probed: under
--              OK=0 it still runs init, which provisions the enclave.
--              The door runs this one argv on the operator's STANDING consent (2469-qigv,
--              command_policy STANDING_CONSENTS); every arm asserts status=exited before
--              reading output, because a refusal is empty output and empty output passed
--              1a and 1c in a first draft.
--   2 ARRAY    known_flags (the array itself, not a count) contains --reset-state, --reset-guest
--   3 EVERY    every `let reset_<x> = user_args.iter().any(|a| a == "--reset-<x>")` flag has
--              an allow-list entry
--   4 CONTROL  an unknown flag is still refused "Unsupported option"
--   5 SCOPE    the door still refuses OK=1, any other argv, --reset-state, and the same argv
--              from any other script, even one naming the fixture in its args or env, and a
--              planted x/tillandsias (status=policy_consent_required, never run)
--
-- Usage: tillandsias-plan script run scripts/lua/test-reset-flags-are-accepted.lua
-- Verdict: ok:reset-flags-accepted:<n> arms | skip:... | violation:...

local fixture = require "common.fixture"
local T = fixture.new("reset-flags-accepted")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()

-- Resolve through the shared probe (721-nyev), never a hardcoded target/ path.
local probe = proc.run{ argv = { SH, "-s" }, cwd = ROOT, timeout_ms = 60000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
    stdin = '. scripts/plan-binary-probe.sh 2>/dev/null\n'
        .. 'b="$(resolve_target_binary tillandsias release . 2>/dev/null)" || b=""\n'
        .. '[ -n "$b" ] || b="$(resolve_target_binary tillandsias debug . 2>/dev/null)" || b=""\n'
        .. 'printf "%s" "$b"\n' }
local BIN = text.trim(probe.stdout or "")
if BIN ~= "" and not fixture.is_abs(BIN) then BIN = ROOT .. "/" .. BIN:gsub("^%./", "") end
if BIN == "" or not fs.exists(BIN) then
    T:skip("no-runnable-tillandsias-binary")
end
BIN = fixture.native_path(BIN)

local function run(flag)
    local r = proc.run{ argv = { BIN, flag }, cwd = ROOT, timeout_ms = 30000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_DESTRUCTIVE_RESET_OK = "0" } }
    local out = (r.stdout or "") .. (r.stderr or "")
    return r.status, r.code, out, "status=" .. tostring(r.status) .. " rc=" .. tostring(r.code)
        .. " decision=" .. tostring(r.decision) .. " [" .. out:sub(1, 200) .. "]"
end

local st, rc, out, why = run("--reset-guest")
local ran = st == "exited"
T:arm("1a a reset flag gets PAST the allow-list at runtime", ran and not text.contains(out, "Unsupported option"), why)
T:arm("1b the dispatch ran: it refused naming the opt-out, destroying nothing",
    ran and text.contains(out, "TILLANDSIAS_DESTRUCTIVE_RESET_OK=0"), why)
T:arm("1c exit is not 2 (the allow-list's own refusal code)", ran and rc ~= 2, why)

local MAIN = fs.read("crates/tillandsias-headless/src/main.rs")
local arr = MAIN:match("let known_flags = %[(.-)%];")
if not arr then T:refuse("known-flags-not-found", "main.rs no longer has `let known_flags = [ ... ];`") end
for _, f in ipairs({ "--reset-state", "--reset-guest" }) do
    T:arm("2 known_flags contains " .. f, text.contains(arr, '"' .. f .. '"'), "array has no entry")
end

local dispatched, missing = {}, {}
for line in MAIN:gmatch("[^\n]+") do
    local f = line:match('^%s*let reset_%l+ = user_args%.iter%(%)%.any%(|a| a == "(%-%-reset%-%l+)"')
    if f and not dispatched[f] then dispatched[f] = true; dispatched[#dispatched + 1] = f end
end
for _, f in ipairs(dispatched) do if not text.contains(arr, '"' .. f .. '"') then missing[#missing + 1] = f end end
T:arm("3 every parsed --reset-* flag has an allow-list entry",
    #dispatched >= 2 and #missing == 0,
    "dispatched=[" .. table.concat(dispatched, " ") .. "] missing=[" .. table.concat(missing, " ") .. "]")

local st2, _, out2, why2 = run("--definitely-not-a-flag-1286")
T:arm("4 CONTROL an unknown flag is still refused", st2 == "exited" and text.contains(out2, "Unsupported option"), why2)

-- 5 SCOPE (2469-qigv). The standing consent covers THIS script, THIS argv and OK=0, nothing
-- else; each neighbour must come back from the door unrun (status=policy_consent_required).
-- The door refuses before spawning, so none of these executes the binary.
local function door(argv, ok)
    local r = proc.run{ argv = argv, cwd = ROOT, timeout_ms = 30000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_DESTRUCTIVE_RESET_OK = ok } }
    return tostring(r.status) .. "/" .. tostring(r.decision)
end
local ASK = "policy_consent_required/consent:policy:soft-reset"
local a1 = door({ BIN, "--reset-guest" }, "1")
T:arm("5a SCOPE OK=1 (a real reset) is still refused by the door", a1 == ASK, a1)
local a2 = door({ BIN, "--reset-guest", "--debug" }, "0")
T:arm("5b SCOPE any other argv is still refused by the door", a2 == ASK, a2)
local a3 = door({ BIN, "--reset-state" }, "0")
T:arm("5c SCOPE --reset-state (which provisions under OK=0) is still refused", a3 == ASK, a3)

-- Another script: the same probe from a script at a different path, run by this runner.
local RUNNER = fixture.plan_binary()
if RUNNER == "" then T:refuse("no-plan-binary", "fixture.plan_binary() resolved nothing; arm 5d needs a runner") end
local d = T:scratch()
fs.write(d.rel .. "/other.lua", 'local r = proc.run{ argv = { ' .. string.format("%q", BIN)
    .. ', "--reset-guest" }, env = { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "0" } }\n'
    .. 'print("other:" .. tostring(r.status) .. "/" .. tostring(r.decision))\n')
local o = proc.run{ argv = { RUNNER, "script", "run", d.abs .. "/other.lua" }, cwd = ROOT, timeout_ms = 60000,
    env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }, env = { PATH = env.get("PATH"), HOME = env.get("HOME") } }
local a4 = (o.stdout or ""):match("other:([^\n]*)") or ("no-answer rc=" .. tostring(o.code) .. " " .. (o.stderr or ""):sub(1, 200))
T:arm("5d SCOPE the same argv from any other script is still refused by the door", a4 == ASK, a4)

-- 5e: the same script name passed to the other script as an argument and in the env names
-- nothing: Request.script comes only from the runner's own argv (the file it was asked to run).
local o2 = proc.run{ argv = { RUNNER, "script", "run", d.abs .. "/other.lua", "--", "scripts/lua/test-reset-flags-are-accepted.lua" },
    cwd = ROOT, timeout_ms = 60000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
    env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_SCRIPT = "scripts/lua/test-reset-flags-are-accepted.lua" } }
local a5 = (o2.stdout or ""):match("other:([^\n]*)") or ("no-answer rc=" .. tostring(o2.code) .. " " .. (o2.stderr or ""):sub(1, 200))
T:arm("5e SCOPE another script naming the fixture in its args and env is still refused", a5 == ASK, a5)

-- 5f: a planted binary with the launcher's basename. The door refuses before spawning, so the
-- planted file never runs (it is an empty file).
local pd = T:scratch()
fs.write(pd.rel .. "/tillandsias", "")
local a6 = door({ fixture.native_path(pd.abs .. "/tillandsias"), "--reset-guest" }, "0")
T:arm("5f SCOPE a planted x/tillandsias is still refused (argv[0] must be the checkout's or the installed launcher)", a6 == ASK, a6)
-- The one env-table case the door cannot express: a Lua table has one value per key, so
-- [OK=0, OK=1] is covered by the command_policy unit test (the LAST value is the one read).
T:finish()
