#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2779-h9hn
-- @env PATH
--
-- test-mo-full-attest-parity.lua — scripts/mo-full-attest.sh and its stage-1
-- Lua port (scripts/lua/mo-full-attest.lua) give the same answer: the same rc,
-- and the Lua's reason word maps to the .sh's sentence. Check scenarios are
-- the .sh fixture's own nine; self scenarios run in a scratch repo with a
-- bare origin. Arm Z is the one place they are MEANT to differ: with no git,
-- the .sh says "branch mismatch" and the Lua says could-not-run.
local fixture = require "common.fixture"
local G = require "common.git"
local T = fixture.new("mo-full-attest-parity")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
local BASH = fixture.posix_shell()
-- The .sh is RETIRED (2779-h9hn stage 3). Parity runs against its last
-- version, read from git at the parent of the commit that deleted it, and
-- placed in a scratch scripts/ with the agent-identity.sh it sources. No
-- cycle-checkout-lock.sh sits beside it, so its record no longer marks the
-- real checkout's lock attested.
local SH_REL = "scripts/mo-full-attest.sh"
local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src, old_from = fs.read(SH_REL), "worktree" else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end
local OLD = T:scratch("old-sh")
fs.mkdir(OLD.rel .. "/scripts")
fs.write(OLD.rel .. "/scripts/mo-full-attest.sh", old_src)
fs.write(OLD.rel .. "/scripts/agent-identity.sh", fs.read("scripts/agent-identity.sh") or T:refuse("setup:no-agent-identity"))
local OLD_SH = OLD.abs .. "/scripts/mo-full-attest.sh"
-- record re-invokes "$0" self, so the copy must be executable
if proc.run{ argv = { "chmod", "+x", OLD_SH }, timeout_ms = 10000 }.code ~= 0 then T:refuse("setup:chmod") end
log.raw("  parity against the .sh at " .. old_from)
local PATH = env.get("PATH")

local function g(args, dir)
    local a = { "-c", "user.name=t", "-c", "user.email=t@t" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = G.run(a, { cwd = dir })
    if r.outcome ~= "ran" then T:refuse("setup:git-" .. args[1]) end
    return text.trim(r.stdout or "")
end

local A = T:git_repo()
local R = T:scratch("origin")
g({ "init", "-q", "--bare", R.abs }, ROOT)
g({ "remote", "add", "origin", R.abs }, A.abs)
g({ "checkout", "-q", "-b", "work/parity" }, A.abs)
local BR = "work/parity"
local HEAD = g({ "rev-parse", "HEAD" }, A.abs)
g({ "push", "-q", "origin", "HEAD:refs/heads/" .. BR }, A.abs)
local W = T:scratch("work")

local function envt(extra)
    local e = { PATH = PATH, HOME = A.abs, PWD = A.abs }
    for k, v in pairs(extra or {}) do e[k] = v end
    return e
end
local function last_line(s, prefix)
    local hit
    for l in (s or ""):gmatch("[^\n]+") do if prefix == nil or l:sub(1, #prefix) == prefix then hit = l end end
    return hit or ""
end
local function both(argv_tail, extra)
    local sa = { BASH, OLD_SH }
    local la = { PLAN, "script", "run", ROOT .. "/scripts/lua/mo-full-attest.lua" }
    for _, x in ipairs(argv_tail) do sa[#sa + 1] = x; la[#la + 1] = x end
    local s = proc.run{ argv = sa, cwd = A.abs, env = envt(extra), timeout_ms = 120000 }
    local l = proc.run{ argv = la, cwd = A.abs, env = envt(extra), timeout_ms = 120000 }
    return s, l
end
local function write(name, body)
    fs.write(W.rel .. "/" .. name, body)
    return W.abs .. "/" .. name
end

local a40, b40 = string.rep("a", 40), string.rep("b", 40)
local real = "2a8b69677e19131183b9dc24b1d76e4d90cd872e"
local fab = "2a8b6967b0d3d0e7b8a1e0a1b8f0e5c4d3a2b1c0"
-- { name, log, probe-sha, rc, .sh substring, lua verdict }
local CHECK = {
    { "no-marker", "some agent work line\nlocal commit made: 4a1410a2\n", a40, 1, "missing MO-FULL terminal marker", "refused:mo-full:no-marker" },
    { "no-marker-but-refused", "Cycle preflight: ok.\nCredential channel guard: blocked:upstream-auth-stale. This blocks the cycle.\nBLOCKED — no committable work performed.\n",
        a40, 1, "REFUSED and stopped: blocked:upstream-auth-stale", "refused:mo-full:cycle-refused:upstream-auth-stale" },
    { "no-marker-prose-only", "the lane was blocked for a while then the provider vanished\n", a40, 1, "NO refusal verdict in the log", "refused:mo-full:no-marker" },
    { "malformed-marker", "MO-FULL: COMPLETE deadbeef " .. BR .. " deadbeef\n", a40, 1, "malformed", "refused:mo-full:malformed-sha" },
    { "unpushed-commit", "MO-FULL: COMPLETE " .. a40 .. " " .. BR .. " " .. b40 .. "\n", b40, 1, "unpushed local commit", "refused:mo-full:unpushed" },
    { "branch-mismatch", "MO-FULL: COMPLETE " .. a40 .. " wrong-branch " .. a40 .. "\n", a40, 1, "branch mismatch", "refused:mo-full:branch-mismatch" },
    { "remote-head-mismatch", "MO-FULL: COMPLETE " .. a40 .. " " .. BR .. " " .. a40 .. "\n", b40, 2, "never reached", "refused:mo-full:remote-never-reached" },
    { "clean-pass", "MO-FULL: COMPLETE " .. a40 .. " " .. BR .. " " .. a40 .. "\n", a40, 0, "MO-FULL: PASS", "ok:mo-full:pass:COMPLETE:" .. BR .. ":" .. a40 },
    { "fabricated-sha", "MO-FULL: COMPLETE " .. fab .. " " .. BR .. " " .. fab .. "\n", real, 2, "never reached", "refused:mo-full:remote-never-reached" },
}
local function judge(name, s, l, rc, sub, want)
    local sv, lv = (s.stdout or "") .. (s.stderr or ""), last_line(l.stdout)
    T:arm(name, s.code == rc and l.code == rc and sv:find(sub, 1, true) ~= nil and lv == want,
        ".sh rc=" .. tostring(s.code) .. " [" .. last_line(sv, "MO-FULL") .. "] lua rc=" .. tostring(l.code) .. " [" .. lv .. "]")
end
for _, c in ipairs(CHECK) do
    local log = write("log-" .. c[1], c[2])
    local s, l = both({ "check", log, "1" }, { MO_FULL_REMOTE_PROBE = "printf '" .. c[3] .. "'" })
    judge("check " .. c[1], s, l, c[4], c[5], c[6])
end

-- self, in A, against the real bare origin (no probe override).
local NONE = W.abs .. "/absent-stamp"
local VERIFIED = write("boundary", HEAD .. "\n")
local STALE = write("stale", b40 .. "\n")
local RECORDED = write("recorded", HEAD .. "\n")
local NOTANC = write("notanc", b40 .. "\n")
local SELF = {
    { "self-no-boundary", { MO_FULL_BOUNDARY_STAMP = NONE }, 1, "no verified startup boundary", "refused:mo-full:no-boundary" },
    { "self-stale-boundary", { MO_FULL_BOUNDARY_STAMP = STALE }, 1, "startup boundary was verified at", "refused:mo-full:stale-boundary" },
    { "self-no-ledger-record", { MO_FULL_BOUNDARY_STAMP = VERIFIED, MO_FULL_RECORD_STAMP = NONE }, 1, "wrote no durable ledger record", "refused:mo-full:no-ledger-record" },
    { "self-record-not-ancestor", { MO_FULL_BOUNDARY_STAMP = VERIFIED, MO_FULL_RECORD_STAMP = NOTANC }, 1, "does not descend from", "refused:mo-full:record-not-ancestor" },
    { "self-bad-disposition", { MO_FULL_DISPOSITION = "MAYBE" }, 1, "invalid MO_FULL_DISPOSITION", "refused:mo-full:bad-disposition" },
    { "self-verified", { MO_FULL_BOUNDARY_STAMP = VERIFIED, MO_FULL_RECORD_STAMP = RECORDED }, 0, "MO-FULL: COMPLETE " .. HEAD,
        "ok:mo-full:marker:COMPLETE:" .. HEAD .. ":" .. BR },
}
for _, c in ipairs(SELF) do
    local s, l = both({ "self", "1" }, c[2])
    judge(c[1], s, l, c[3], c[4], c[5])
end
-- self, HEAD ahead of origin: never reached (rc 2) on both.
g({ "commit", "-q", "--allow-empty", "-m", "unpushed" }, A.abs)
local H2 = g({ "rev-parse", "HEAD" }, A.abs)
local V2 = write("boundary2", H2 .. "\n")
local s, l = both({ "self", "1" }, { MO_FULL_BOUNDARY_STAMP = V2, MO_FULL_DISPOSITION = "BLOCKED" })
judge("self-unpushed-head", s, l, 2, "is not durably on origin/" .. BR, "refused:mo-full:not-on-remote")

-- record (2779-h9hn stage 2a): each implementation writes its OWN ledger and
-- stamp; both must exit alike and append the same marker line.
g({ "checkout", "-q", "-B", "work/rec" }, A.abs)
g({ "push", "-q", "-f", "origin", "HEAD:refs/heads/work/rec" }, A.abs)
local RH = g({ "rev-parse", "HEAD" }, A.abs)
local RB = write("rboundary", RH .. "\n")
local function rec_run(which, ledger, stampf, boundary)
    local e = envt{ MO_FULL_BOUNDARY_STAMP = boundary, MO_FULL_RECORD_STAMP = stampf, MO_FULL_HOST = "parity" }
    local argv = which == "sh" and { BASH, OLD_SH, "record", ledger, "1" }
        or { PLAN, "script", "run", ROOT .. "/scripts/lua/mo-full-attest.lua", "record", ledger, "1" }
    return proc.run{ argv = argv, cwd = A.abs, env = e, timeout_ms = 120000 }
end
local function slurp(p) local r = proc.run{ argv = { "cat", p }, timeout_ms = 5000 }; return r.code == 0 and (r.stdout or "") or nil end
local want = "MO-FULL: COMPLETE " .. RH .. " work/rec " .. RH
local rs = rec_run("sh", W.abs .. "/ledger-sh.md", W.abs .. "/stamp-sh", RB)
local rl = rec_run("lua", W.abs .. "/ledger-lua.md", W.abs .. "/stamp-lua", RB)
local ls_, ll = slurp(W.abs .. "/ledger-sh.md") or "", slurp(W.abs .. "/ledger-lua.md") or ""
T:arm("record-verified both rc 0, same marker line, a heading naming the host, the stamp names HEAD",
    rs.code == 0 and rl.code == 0 and last_line(ls_, "MO-FULL") == want and last_line(ll, "MO-FULL") == want
        and ll:find("\n## %d%d%d%d%-%d%d%-%d%dT[^\n]* parity\n") ~= nil and ls_:find(" parity\n", 1, true) ~= nil
        and text.trim(slurp(W.abs .. "/stamp-lua") or "") == RH and text.trim(slurp(W.abs .. "/stamp-sh") or "") == RH
        and last_line(rl.stdout) == "ok:mo-full:recorded:COMPLETE:" .. RH .. ":work/rec",
    ".sh rc=" .. tostring(rs.code) .. " lua rc=" .. tostring(rl.code) .. " [" .. last_line(rl.stdout) .. "] lua ledger tail: " .. ll:sub(-160))
local ns = rec_run("sh", W.abs .. "/ledger-sh2.md", W.abs .. "/stamp-sh2", W.abs .. "/absent-stamp")
local nl = rec_run("lua", W.abs .. "/ledger-lua2.md", W.abs .. "/stamp-lua2", W.abs .. "/absent-stamp")
T:arm("record-no-boundary both rc 1, no ledger written by either",
    ns.code == 1 and nl.code == 1 and last_line(nl.stdout) == "refused:mo-full:no-boundary"
        and slurp(W.abs .. "/ledger-sh2.md") == nil and slurp(W.abs .. "/ledger-lua2.md") == nil,
    ".sh rc=" .. tostring(ns.code) .. " lua rc=" .. tostring(nl.code) .. " [" .. last_line(nl.stdout) .. "]")

-- host: the override, and the default chain.
for _, case in ipairs{ { "host-override", { MO_FULL_HOST = "Some-Label" } }, { "host-default", {} } } do
    local hs, hl = both({ "host" }, case[2])
    local sv = text.trim(hs.stdout or "")
    T:arm(case[1] .. " both name the same label", hs.code == 0 and hl.code == 0 and sv ~= "" and last_line(hl.stdout) == "ok:mo-full:host:" .. sv,
        ".sh [" .. sv .. "] lua [" .. last_line(hl.stdout) .. "]")
end
-- detached and main.
g({ "checkout", "-q", "--detach" }, A.abs)
s, l = both({ "self", "1" }, {})
judge("self-detached", s, l, 1, "detached HEAD", "refused:mo-full:detached")
g({ "checkout", "-q", "-B", "main" }, A.abs)
s, l = both({ "self", "1" }, {})
judge("self-on-main", s, l, 1, "protected branch 'main'", "refused:mo-full:on-main")

-- Z: every tool both scripts use, except git (an empty PATH also hides cat,
-- grep and bash, and then neither side reaches the git question).
local EMPTY = T:scratch("nogit")
for _, t in ipairs{ "cat", "sleep", "grep", "tail", "awk", "tr", "date", "bash", "sh", "rm", "mktemp", "dirname", "env" } do
    local w = fixture.which(t, PATH)
    if not w then T:refuse("setup:no-" .. t) end
    proc.run{ argv = { "ln", "-s", w, EMPTY.abs .. "/" .. t }, timeout_ms = 10000 }
end
if fixture.which("git", EMPTY.abs) then T:refuse("setup:git-still-visible") end
local log = write("log-z", "MO-FULL: COMPLETE " .. a40 .. " main " .. a40 .. "\n")
local zs = proc.run{ argv = { BASH, OLD_SH, "check", log, "1" }, cwd = A.abs,
    env = { PATH = EMPTY.abs, HOME = A.abs, PWD = A.abs, MO_FULL_REMOTE_PROBE = "printf '" .. a40 .. "'" }, timeout_ms = 60000 }
local zl = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/mo-full-attest.lua", "check", log, "1" }, cwd = A.abs,
    env = { PATH = EMPTY.abs, HOME = A.abs, PWD = A.abs, MO_FULL_REMOTE_PROBE = "printf '" .. a40 .. "'" }, timeout_ms = 60000 }
T:arm("Z PREMISE+SUBJECT no git: the .sh reports a branch mismatch, the Lua could-not-run",
    ((zs.stdout or "") .. (zs.stderr or "")):find("branch mismatch", 1, true) ~= nil and zl.code == 3 and last_line(zl.stdout) == "could-not-run:mo-full:git",
    ".sh [" .. last_line(zs.stdout, "MO-FULL") .. "] lua rc=" .. tostring(zl.code) .. " [" .. last_line(zl.stdout) .. "]")

T:finish()
