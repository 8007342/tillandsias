#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2764-sbrf, order:767-iukh, order:848-bx2q
--
-- test-pre-push-mo-full-lane.lua — the pre-push plan-only lane's attestation
-- check after the port (2764-sbrf). The lane now asks
-- scripts/lua/check-mo-full-attestations.lua through the plan binary, so the
-- coordinator required an arm for every way the RUNNER can be missing or
-- stale: each must refuse WITH ITS OWN NAMED REASON, never pass silently.
--
-- Each arm builds a scratch repo exactly as litmus-plan-only-push-lane-shape's
-- attestation steps do (hook installed, bare origin, a base ledger pushed),
-- appends one attestation and runs a REAL `git push`, then asserts:
--   * the specific message that arm exists for (not just "refused"), so an
--     earlier, unrelated refusal cannot pass for it, and
--   * whether origin moved.
--   1 ACCEPT  a well-formed append passes and origin advances
--   2 REFUSE  two markers under one heading (passes every line test) is refused by the Lua checker
--   3 REFUSE  the checker file is absent           -> "…lua absent…"
--   4 REFUSE  no plan binary resolves              -> "no tillandsias-plan resolves"
--   5 REFUSE  the binary resolves but cannot run   -> "resolved but does not run here"
--   6 REFUSE  the binary predates `script run`     -> "predates `script run`"
--
-- Verdict: ok:pre-push-mo-full-lane:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("pre-push-mo-full-lane")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
if not PLAN:find("^/") then PLAN = ROOT .. "/" .. PLAN end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the hook is bash)") end

local W = T:scratch("mofull-lane")
local SHA1, SHA2 = string.rep("0", 39) .. "1", string.rep("0", 39) .. "2"

local function world(name)
    local d = W.abs .. "/" .. name
    -- 2779-h9hn: the checker takes its host label from MO_FULL_HOST (common.mofull_host)
    local base = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1", MO_FULL_HOST = "fixture-nonledger-host",
        GIT_AUTHOR_NAME = "l", GIT_AUTHOR_EMAIL = "l@t", GIT_COMMITTER_NAME = "l", GIT_COMMITTER_EMAIL = "l@t" }
    local function g(...)
        local spec = { "git", ... }
        spec.cwd, spec.env, spec.timeout_ms = d .. "/work", base, 60000
        local r = T:run(spec)
        if r.code ~= 0 then T:refuse("setup-failed", name .. ": git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr)) end
        return r
    end
    T:run{ "git", "init", "-q", "-b", "main", d .. "/work", env = base }
    T:run{ "git", "init", "-q", "--bare", d .. "/origin.git", env = base }
    local rel = W.rel .. "/" .. name .. "/work"
    for _, p in ipairs({ "scripts", "scripts/hooks", "scripts/lua", "lib", "lib/lua", "lib/lua/common", "plan", "plan/index.d", "plan/loop_status.d", "plan/mo-full-attestations.d" }) do
        fs.mkdir(rel .. "/" .. p)
    end
    fs.write(rel .. "/plan/index.yaml", "packets: []\n")
    for _, f in ipairs({ "scripts/gate-stamp.sh", "scripts/hooks/pre-push-local-gate.sh", "scripts/plan-lane-paths.txt",
        "scripts/plan-binary-probe.sh", "scripts/lua/check-mo-full-attestations.lua",
        "lib/lua/common/mofull_host.lua", "lib/lua/common/git.lua", "lib/lua/common/proc.lua", "lib/lua/common/shell.lua" }) do
        fs.write(rel .. "/" .. f, fs.read(f))
    end
    fs.write(rel .. "/plan/mo-full-attestations.d/fixturehost.md",
        "## 2026-08-16T00:00:00Z fixturehost\nMO-FULL: COMPLETE " .. SHA1 .. " main " .. SHA1 .. "\n")
    g("config", "core.hooksPath", d .. "/work/.git/hooks")
    g("add", "-A"); g("commit", "-qm", "base")
    g("remote", "add", "origin", d .. "/origin.git"); g("push", "-q", "origin", "main")
    fs.write(rel .. "/.git/hooks/pre-push",
        "#!/usr/bin/env bash\nexec bash \"$(git rev-parse --show-toplevel)/scripts/hooks/pre-push-local-gate.sh\" \"$@\"\n")
    T:run{ "chmod", "+x", d .. "/work/.git/hooks/pre-push", env = base }
    return { d = d, rel = rel, env = base, g = g }
end

local function attest(w, marker)
    local f = w.rel .. "/plan/mo-full-attestations.d/fixturehost.md"
    fs.write(f, fs.read(f) .. "\n## 2026-08-16T01:00:00Z fixturehost\n" .. marker .. "\n")
    w.g("add", "-A"); w.g("commit", "-qm", "att")
end

local function push(w, plan_bin)
    local e = {}
    for k, v in pairs(w.env) do e[k] = v end
    e.TILLANDSIAS_PLAN_BIN = plan_bin
    local r = T:run{ "git", "push", "origin", "main", cwd = w.d .. "/work", env = e, timeout_ms = 120000 }
    local head = text.trim(T:run{ "git", "rev-parse", "HEAD", cwd = w.d .. "/work", env = w.env }.stdout or "")
    local remote = text.trim(T:run{ "git", "rev-parse", "main", cwd = w.d .. "/origin.git", env = w.env }.stdout or "")
    return r.code, (r.stdout or "") .. (r.stderr or ""), remote == head
end

local function stub(w, name, body)
    local p = w.d .. "/" .. name
    fs.write(w.rel:gsub("/work$", "") .. "/" .. name, body)
    T:run{ "chmod", "+x", p, env = w.env }
    return p
end

local GOOD = "MO-FULL: COMPLETE " .. SHA2 .. " main " .. SHA2

local w = world("accept")
attest(w, GOOD)
local rc, out, moved = push(w, PLAN)
T:arm("1 ACCEPT a well-formed append passes and origin advances",
    rc == 0 and moved and out:find("plan-only lane clean", 1, true) ~= nil, "rc=" .. rc .. " moved=" .. tostring(moved) .. " " .. out:sub(-400))

w = world("malformed")
-- line-grammar clean (the lane's added-lines filter passes it), so it reaches
-- the checker. LOCAL != REMOTE is caught by the lane itself; two well-formed
-- markers under ONE heading pass every line test and only the whole-ledger
-- checker refuses the pairing
attest(w, GOOD .. "\n" .. GOOD)
rc, out, moved = push(w, PLAN)
T:arm("2 REFUSE two markers under one heading reach and are refused by the Lua checker",
    rc ~= 0 and not moved and out:find("check-mo-full-attestations refused", 1, true) ~= nil, "rc=" .. rc .. " " .. out:sub(-400))

w = world("absent")
T:run{ "git", "rm", "-q", "scripts/lua/check-mo-full-attestations.lua", cwd = w.d .. "/work", env = w.env }
w.g("commit", "-qm", "drop checker")
w.g("push", "-q", "--no-verify", "origin", "main")
attest(w, GOOD)
rc, out, moved = push(w, PLAN)
T:arm("3 REFUSE the checker absent is named",
    rc ~= 0 and not moved and out:find("check-mo-full-attestations.lua absent", 1, true) ~= nil, "rc=" .. rc .. " " .. out:sub(-400))

w = world("no-runner")
attest(w, GOOD)
rc, out, moved = push(w, w.d .. "/no-such-plan-binary")
T:arm("4 REFUSE no plan binary is named",
    rc ~= 0 and not moved and out:find("no tillandsias-plan resolves to run it", 1, true) ~= nil, "rc=" .. rc .. " " .. out:sub(-400))

w = world("not-runnable")
attest(w, GOOD)
rc, out, moved = push(w, stub(w, "dead-plan", "#!/bin/sh\nexit 126\n"))
T:arm("5 REFUSE a runner that does not run here is named",
    rc ~= 0 and not moved and out:find("resolved but does not run here", 1, true) ~= nil, "rc=" .. rc .. " " .. out:sub(-400))

w = world("predates")
attest(w, GOOD)
rc, out, moved = push(w, stub(w, "old-plan", "#!/bin/sh\ncase \"$1\" in capabilities) echo check; echo validate-yaml;; esac\nexit 0\n"))
T:arm("6 REFUSE a runner that predates script run is named",
    rc ~= 0 and not moved and out:find("predates `script run`", 1, true) ~= nil, "rc=" .. rc .. " " .. out:sub(-400))

T:finish()
