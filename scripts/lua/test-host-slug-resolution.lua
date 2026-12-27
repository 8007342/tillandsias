#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1337-3tk6, order:2600-jatc
-- @env PATH HOME
--
-- test-host-slug-resolution.lua — ORDER 1337-3tk6. Port of
-- scripts/test-host-slug-resolution.sh (shell-to-lua debt).
--
-- Both scripts that stamp a HOST into something durable resolved it through
-- the `hostname` executable with a literal "unknown" fallback. The forge image
-- has no `hostname`, so every forge pushed salvage/unknown/... and committed
-- "plan(unknown): ..." while $HOSTNAME, /etc/hostname and `uname -n` all
-- answered. The fallback invented a name instead of refusing. Both now use
-- the shared resolver, scripts/agent-identity.sh node-name (743-mgf3).
--
--   0 CAN MEASURE  the resolver exists and answers; otherwise could-not-run
--   1 the pre-fix chain (`hostname`) yields `unknown` here, or this host has a
--     working hostname and cannot demonstrate the defect (said, not failed)
--   2 neither subject carries a literal HOST="unknown" placeholder
--   3 both subjects call agent-identity.sh
--   5 the REAL subjects resolve their host from `./<subject>` inside scripts/
--     (positive checkpoint: salvage prints the sentinel; push-plan reaches its
--     fetch refusal)
--   6 the REAL subjects REFUSE when the resolver answers nothing — the
--     behavioural form of arm 2, which a placeholder of another spelling passes
--   7 each refusal names why and the remedy (agent-identity.sh node-name; for
--     salvage's non-executable resolver, chmod +x), and the remedy, EXECUTED,
--     clears it (1247-hun3)
-- The shell fixture's arm 4 ran a COPY of the resolution line in a probe script
-- and was superseded by arm 6 (its own header said so: the copy passed while the
-- real line differed). The port drops it rather than carry a self-test.
--
-- GRAMMAR ok:host-slug-resolution:<n> arms | violation:host-slug-resolution:<n>-failed | could-not-run

local fixture = require "common.fixture"
local T = fixture.new("host-slug-resolution")
local ROOT, SH, PLAN = fixture.repo_root(), fixture.posix_shell(), fixture.plan_binary()
local AI = "scripts/agent-identity.sh"
local SUBJECTS = { "salvage-dirty-worktree.sh", "push-plan-fragments-to-trunk.sh" }

-- 0
local ai = T:run{ ROOT .. "/" .. AI, "node-name", timeout_ms = 30000 }
local resolved = text.trim(ai.stdout or "")
if ai.code ~= 0 and resolved == "" then
    verdict.could_not_run("host-slug-resolution", AI .. " node-name did not answer — a MEASUREMENT failure, not a verdict on the subjects")
end
if resolved == "" then
    verdict.could_not_run("host-slug-resolution", AI .. " node-name printed nothing on this host")
end
out.line("note: resolver answers [" .. resolved .. "]")

-- 1 the old chain, executed
local old = T:run{ SH, "-s", stdin = "hostname -s 2>/dev/null || hostname 2>/dev/null || true\n", timeout_ms = 10000 }
local old_host = (old.stdout or ""):lower():gsub("[^a-z0-9-]", "")
if old_host == "" then old_host = "unknown" end
if old_host == resolved then
    out.line("note: arm 1 — this host HAS a working hostname ([" .. old_host .. "]) so it cannot demonstrate the defect; arms 2-7 still assert the fix")
end
T:arm("1 the pre-fix chain yields unknown here, or agrees with the resolver", old_host == "unknown" or old_host == resolved,
    "the old chain produced [" .. old_host .. "], neither 'unknown' nor the resolved [" .. resolved .. "]")

-- 2, 3
for _, s in ipairs(SUBJECTS) do
    local src = fs.read("scripts/" .. s) or ""
    T:arm("2 " .. s .. " has no literal placeholder", not (src:find('HOST="unknown"', 1, true) or src:find("HOST=unknown", 1, true)),
        "falls back to a literal placeholder")
    T:arm("3 " .. s .. " calls the shared resolver", src:find("agent-identity.sh", 1, true) ~= nil,
        "does not call scripts/agent-identity.sh node-name")
end

-- A scratch repo holding the REAL subject, its probe dependency and a stub resolver.
local function setup(subj, resolver_body)
    local d = T:git_repo("hs")
    fs.mkdir(d.rel .. "/scripts")
    fs.write(d.rel .. "/scripts/" .. subj, fs.read("scripts/" .. subj))
    fs.write(d.rel .. "/scripts/plan-binary-probe.sh", fs.read("scripts/plan-binary-probe.sh"))
    fs.write(d.rel .. "/scripts/agent-identity.sh", "#!/usr/bin/env bash\n" .. resolver_body .. "\n")
    T:must{ "chmod", "+x", d.abs .. "/scripts/agent-identity.sh", d.abs .. "/scripts/" .. subj }
    return d
end
local function run(d, subj, from_scripts)
    local r = T:run{ "./" .. (from_scripts and "" or "scripts/") .. subj, "probe-slug",
        cwd = d.abs .. (from_scripts and "/scripts" or ""), env = { TILLANDSIAS_PLAN_BIN = PLAN }, timeout_ms = 60000 }
    return (r.stdout or "") .. (r.stderr or ""), r.code
end
local function checkpoint(subj, o)
    if subj == "salvage-dirty-worktree.sh" then return o:find("armsentinel", 1, true) ~= nil end
    return o:find("refused:fragments-to-trunk:fetch", 1, true) ~= nil
end
local function first(o) return (o:match("[^\n]*") or "") end

-- 5 resolution survives ./<subject> from inside scripts/
for _, s in ipairs(SUBJECTS) do
    local d = setup(s, "echo armsentinel")
    local o, rc = run(d, s, true)
    T:arm("5 " .. s .. " resolves its host from a subdirectory-relative call",
        not o:find("refused:host-unresolved", 1, true) and checkpoint(s, o),
        "rc=" .. tostring(rc) .. " first line: " .. first(o))
end

-- 6 a silent resolver must be REFUSED, whatever a placeholder would be spelled
for _, s in ipairs(SUBJECTS) do
    local d = setup(s, "exit 0")
    local o, rc = run(d, s, false)
    T:arm("6 " .. s .. " refuses when the resolver answers nothing", o:find("refused:host-unresolved", 1, true) ~= nil,
        "did NOT refuse (rc=" .. tostring(rc) .. ") — a placeholder of some spelling; first line: " .. first(o))
end

-- 7 the refusal affords its remedy, and the remedy clears it
local function affords(o, remedy)
    local a = o:find("refused:host-unresolved", 1, true)
    local w = a and o:find("  why: ", a, true)
    local r = w and o:find("  remedy: ", w, true)
    return r and o:find(remedy, r, true) ~= nil
end
for _, s in ipairs(SUBJECTS) do
    local d = setup(s, "exit 0")
    local o = run(d, s, false)
    T:arm("7a " .. s .. " silent-resolver refusal names agent-identity.sh node-name", affords(o, "agent-identity.sh node-name"),
        "no why:/remedy: naming scripts/agent-identity.sh node-name (1247-hun3)")
    if s == "salvage-dirty-worktree.sh" and not fixture.keeps_modes() then
        out.line("skip: 7b this host keeps no unix file modes (Windows)")
    elseif s == "salvage-dirty-worktree.sh" then
        T:must{ "chmod", "-x", d.abs .. "/scripts/agent-identity.sh" }
        o = run(d, s, false)
        T:arm("7b " .. s .. " not-executable refusal names chmod +x", affords(o, "chmod +x"),
            "no why:/remedy: naming chmod +x (1247-hun3)")
    end
    fs.write(d.rel .. "/scripts/agent-identity.sh", "#!/usr/bin/env bash\necho armsentinel\n")
    T:must{ "chmod", "+x", d.abs .. "/scripts/agent-identity.sh" }
    o = run(d, s, false)
    T:arm("7c " .. s .. " passes the resolution gate once the remedy is applied",
        not o:find("refused:host-unresolved", 1, true) and checkpoint(s, o), "first line: " .. first(o))
end
T:finish()
