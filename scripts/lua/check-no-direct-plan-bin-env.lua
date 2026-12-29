#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2815-heta, order:2813-xihx, spec:ci-release
-- @env TILLANDSIAS_PLAN_BIN_RATCHET_ROOT
--
-- check-no-direct-plan-bin-env.lua — ONE resolver reads TILLANDSIAS_PLAN_BIN:
-- common.fixture.plan_binary() (and its named_plan_binary()). It also reads
-- TILLANDSIAS_SCRIPT_RUNNER_BIN, the runner build.sh's _run_lua_decider hands
-- every decider (1570-mxcg), then the shared probe. A script that reads
-- TILLANDSIAS_PLAN_BIN itself and falls back to <root>/target/release spawns a
-- missing path in a worktree with no target/ (spawn ENOENT): 2813-xihx fixed
-- one such fixture, 2815-heta moved the other 131, and this ratchet keeps the
-- count at zero.
--
-- WHAT IT REFUSES: in any .lua file under scripts/lua or lib/lua (tracked or
-- untracked), a code line that CALLS a getter with the single argument
-- "TILLANDSIAS_PLAN_BIN" (env.get, os.getenv, or a local alias such as getenv,
-- envs, eget). Comment lines are not judged. Writing the variable (a child's
-- env table, env.set) is not a read and is never refused.
--
-- ALSO REFUSED (2815-heta, run 312): a BARE "tillandsias-plan" used as the
-- binary to spawn or as a fallback -- `or "tillandsias-plan"`, `X = "tillandsias-plan"`,
-- argv = { "tillandsias-plan", ... }, a candidate list ending in it. The spawn
-- then searches PATH, which on macuahuitl answered a stale ~/.local/bin copy
-- and evicted #2353. Crate names (`-p", "tillandsias-plan"`), artifact names
-- and argv a policy fixture evaluates as DATA (eval{ "tillandsias-plan", ...})
-- do not match these shapes, or are allowlisted / marked with a reason.
--
-- ALLOWED: common/fixture.lua (the resolver) and the files in ALLOW below,
-- each with the reason the shared resolver cannot answer its question; and a
-- single line carrying `plan-bin-env-ok: <reason>` (the reason is required),
-- used by deciders whose fixtures run them on a scratch root with no lib/lua,
-- as the fallback of a pcall'd require of common.fixture.
--
-- TILLANDSIAS_PLAN_BIN_RATCHET_ROOT: a repo-relative tree to judge instead of
-- the checkout (the litmus plants readers in a scratch repo).
--
--   ok:no-direct-plan-bin-env:<n> checked                0
--   violation:no-direct-plan-bin-env:<n>                 1   (each site on stderr, with why and remedy)
--   could-not-run:no-direct-plan-bin-env:<reason>        3

local NAME = "no-direct-plan-bin-env"

local ALLOW = {
    ["lib/lua/common/fixture.lua"] =
        "the resolver itself",
    ["scripts/lua/check-no-direct-plan-bin-env.lua"] =
        "this ratchet: its BARE patterns and their example comments name the shapes it refuses",
    ["scripts/lua/select-work-batch.lua"] =
        "its own resolver reports whether the binary was an EXPLICIT override, and its refusal names the override's value (704-zcgi): the shared resolver answers a path, not that",
    ["scripts/lua/test-forge-plan-bin-staging.lua"] =
        "names the staged ARTIFACT files (router-sidecar, otp, control-wire, tillandsias-plan) it checks exist; nothing is spawned",
    ["scripts/lua/test-command-policy-consent.lua"] =
        "eval{ \"tillandsias-plan\", \"policy\", ... } is an argv the policy evaluates as DATA, never spawned",
    ["scripts/lua/check-claims-across-branches.lua"] =
        "asks whether an override is INHERITED at all (2323-wwaa: a wrapper that already passes --index), not which binary to run",
}

local function err(s) io.stderr:write(s .. "\n") end

local ROOT = env.get("TILLANDSIAS_PLAN_BIN_RATCHET_ROOT") or ""
if ROOT == "" then ROOT = "." end
if ROOT:sub(1, 1) == "/" or ROOT:find("^%a:[/\\]") then
    verdict.emit("could-not-run:" .. NAME .. ":root-not-repo-relative", 3)
end

local r = proc.run{ argv = { "git", "-C", ROOT, "ls-files", "--cached", "--others", "--exclude-standard",
    "--", "scripts/lua", "lib/lua" }, timeout_ms = 60000 }
if r.status ~= "exited" or r.code ~= 0 then
    err("why  git ls-files did not run in " .. ROOT .. ": " .. tostring(r.status) .. " " .. tostring(r.stderr))
    err("remedy  run from a git checkout, or point TILLANDSIAS_PLAN_BIN_RATCHET_ROOT at one")
    verdict.emit("could-not-run:" .. NAME .. ":git-ls-files-failed", 3)
end

local seen, files = {}, {}
for f in ((r.stdout or ""):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
    if f:match("%.lua$") and not seen[f] then seen[f] = true; files[#files + 1] = f end
end
table.sort(files)

-- A getter called with exactly the one literal argument.
local READ = "[%w_%.:]+%(%s*[\"']TILLANDSIAS_PLAN_BIN[\"']%s*%)"
-- A bare plan-binary name in a spawn or fallback position.
local BARE = {
    "or%s+[\"']tillandsias%-plan[\"']",                         -- x or "tillandsias-plan"
    "[^=~<>]=%s*[\"']tillandsias%-plan[\"']%s*$",                -- PLAN = "tillandsias-plan"
    "[^=~<>]=%s*[\"']tillandsias%-plan[\"']%s*[%-;e]",           -- ... then PLAN = "tillandsias-plan" end / -- note
    "argv%s*=%s*{%s*[\"']tillandsias%-plan[\"']",               -- argv = { "tillandsias-plan", ... }
    "^%s*{%s*[\"']tillandsias%-plan[\"']%s*,",                  -- a bare argv table on its own line
    ",%s*[\"']tillandsias%-plan[\"']%s*}",                      -- { ..., "tillandsias-plan" } candidates
}
local function bare_spawn(line)
    for _, p in ipairs(BARE) do
        if line:find(p) and not (p:sub(1, 1) == "," and line:find("[\"']%-p[\"']%s*,%s*[\"']tillandsias%-plan[\"']")) then
            return true
        end
    end
    return false
end
-- 2910-k2ny: READ needs the variable's name and every BARE pattern the quoted binary name.
local scan = require "common.line_scan"
local NEEDS = { "TILLANDSIAS_PLAN_BIN", "tillandsias-plan\"", "tillandsias-plan'" }
local checked, sites, bare = 0, {}, {}
for _, f in ipairs(files) do
    local path = ROOT == "." and f or (ROOT .. "/" .. f)
    local ok, body = pcall(fs.read, path)
    if ok and type(body) == "string" then
        checked = checked + 1
        if not ALLOW[f] and scan.may_contain(body, NEEDS) then
            local n = 0
            for line in (body:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
                n = n + 1
                if not line:match("^%s*%-%-") and line:find(READ) and not line:find("plan%-bin%-env%-ok:%s*%S") then
                    sites[#sites + 1] = f .. ":" .. n .. ": " .. text.trim(line)
                end
                if not line:match("^%s*%-%-") and bare_spawn(line) and not line:find("plan%-bin%-env%-ok:%s*%S") then
                    bare[#bare + 1] = f .. ":" .. n .. ": " .. text.trim(line)
                end
            end
        end
    end
end

if #bare > 0 then
    for _, s in ipairs(bare) do err("bare tillandsias-plan spawn or fallback: " .. s) end
    err("why  a bare name spawns whatever PATH answers first; run 312 evicted #2353 on a stale ~/.local/bin copy from 2026-12-07 (2815-heta)")
    err("remedy  use require(\"common.fixture\").plan_binary() or named_plan_binary() and refuse (could-not-run) on a miss; data or artifact names go in ALLOW, or carry `plan-bin-env-ok: <reason>` on the line")
end
if #sites + #bare > 0 then
    for _, s in ipairs(sites) do err("direct TILLANDSIAS_PLAN_BIN reader: " .. s) end
    err("why  a script that reads TILLANDSIAS_PLAN_BIN itself misses TILLANDSIAS_SCRIPT_RUNNER_BIN (the runner build.sh hands every decider) and spawns a missing <root>/target/release path in a fresh worktree (2813-xihx, 2815-heta)")
    err("remedy  use require(\"common.fixture\").plan_binary() (\"\" on miss) or named_plan_binary(); if the script must read the variable itself, add it to ALLOW in scripts/lua/check-no-direct-plan-bin-env.lua with the reason")
    verdict.emit("violation:" .. NAME .. ":" .. (#sites + #bare), 1)
end
verdict.emit("ok:" .. NAME .. ":" .. checked .. " checked", 0)
