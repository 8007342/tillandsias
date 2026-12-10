-- @env PATH HOME
-- @trace spec:podman-registries-config, order:2741-u47a
--
-- test-setup-podman-registries-parity.lua — scripts/lua/setup-podman-registries.lua
-- against the shell original it replaced (scripts/setup-podman-registries.sh and
-- the common.sh it sourced, read from git history at the pre-port commit), SIDE
-- BY SIDE in scratch config homes with a stub podman. Nothing reaches the real
-- ~/.config/containers or a real podman.
--   1 PARITY  for each scenario both leave the same config tree (file names and
--             bytes) and the same exit status:
--             a fresh home; an identical target (no .prev); a differing target
--             (one .prev); legacy backups, one identical (pruned) and one
--             divergent (kept)
--   2 REFUSAL a missing source registries.conf fails both, with exit 1
--   3 MUTANT  a port that skips the rollback copy fails arm 1
-- Without the pre-port commit (a shallow clone) arms 1-3 are a named skip.
--
-- Verdict: ok:podman-registries-parity:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("podman-registries-parity")
local SH, PLAN, ROOT = fixture.posix_shell(), fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local PORT = "scripts/lua/setup-podman-registries.lua"
local PRE = "04a64b1c0f53"  -- trunk at 2741-u47a's claim: the last commit with the .sh

local S = T:scratch("reg")
local function show(path)
    local r = proc.run{ argv = { "git", "show", PRE .. ":" .. path }, cwd = ROOT, timeout_ms = 10000 }
    return r.code == 0 and r.stdout or nil
end
local orig, common = show("scripts/setup-podman-registries.sh"), show("scripts/common.sh")
if not (orig and common) then
    out.line("skip: 1 2 3 the pre-port original (git " .. PRE .. ") is unavailable here; named, not passed")
    T:finish()
end
-- A scratch checkout root for the original (it reads <root>/.config/containers).
fs.mkdir(S.rel .. "/root/scripts"); fs.mkdir(S.rel .. "/root/.config/containers")
fs.write(S.rel .. "/root/scripts/setup-podman-registries.sh", orig)
fs.write(S.rel .. "/root/scripts/common.sh", common)
T:must{ "chmod", "+x", S.abs .. "/root/scripts/setup-podman-registries.sh" }
local NEW = "unqualified-search-registries = [\"docker.io\"]\nshort-name-mode = \"enforcing\"\n"
fs.write(S.rel .. "/root/.config/containers/registries.conf", NEW)
-- The stub podman: answers --version and the short-name query, nothing else.
fs.mkdir(S.rel .. "/bin")
fs.write(S.rel .. "/bin/podman", "#!/bin/sh\ncase \"$1\" in --version) echo 'podman version 5.0.0' ;; info) echo enforcing ;; *) exit 0 ;; esac\n")
T:must{ "chmod", "+x", S.abs .. "/bin/podman" }
local PATHV = S.abs .. "/bin:/usr/bin:/bin"

local function home(tag, target, backups)
    local h = S.abs .. "/" .. tag
    fs.mkdir(S.rel .. "/" .. tag .. "/containers")
    if target then fs.write(S.rel .. "/" .. tag .. "/containers/registries.conf", target) end
    for name, body in pairs(backups or {}) do fs.write(S.rel .. "/" .. tag .. "/containers/" .. name, body) end
    return h
end
local function tree(h)
    local names = fs.list(h .. "/containers") or {}
    table.sort(names)
    local parts = {}
    for _, n in ipairs(names) do parts[#parts + 1] = n .. "=" .. (fs.read(h .. "/containers/" .. n) or "?") end
    return table.concat(parts, "|")
end
local function run_old(h)
    return T:run{ SH, S.abs .. "/root/scripts/setup-podman-registries.sh", cwd = S.abs,
        env = { PATH = PATHV, HOME = S.abs, XDG_CONFIG_HOME = h, PODMAN = "podman" }, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }.code
end
local function run_port(h, port)
    return T:run{ PLAN, "script", "run", port or PORT, "--", "--root", S.abs .. "/root", cwd = ROOT,
        env = { PATH = PATHV, HOME = S.abs, XDG_CONFIG_HOME = h, PODMAN = "podman" }, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }.code
end

local SCEN = {
    { "fresh", nil, nil },
    { "same", NEW, nil },
    { "differs", "old content\n", nil },
    { "legacy", NEW, { ["registries.conf.backup.1"] = NEW, ["registries.conf.backup.2"] = "divergent\n" } },
}
local function parity(port, tag)
    local bad = {}
    for _, s in ipairs(SCEN) do
        local ho, hp = home(tag .. "-o-" .. s[1], s[2], s[3]), home(tag .. "-p-" .. s[1], s[2], s[3])
        local co, cp = run_old(ho), run_port(hp, port)
        local to, tp = tree(ho), tree(hp)
        if co ~= cp or to ~= tp then bad[#bad + 1] = s[1] .. " rc=" .. co .. "/" .. cp .. " old=[" .. to .. "] port=[" .. tp .. "]" end
    end
    return bad
end
local bad = parity(nil, "real")
T:arm("1 PARITY the port leaves the original's config tree and status in 4 scenarios", #bad == 0, table.concat(bad, " || "))

-- 2: a missing source registries.conf.
fs.write(S.rel .. "/root/.config/containers/registries.conf", "")
T:must{ "rm", "-f", S.abs .. "/root/.config/containers/registries.conf" }
local co, cp = run_old(home("nosrc-o")), run_port(home("nosrc-p"))
T:arm("2 REFUSAL a missing source fails both with exit 1", co == 1 and cp == 1, "rc=" .. co .. "/" .. cp)
fs.write(S.rel .. "/root/.config/containers/registries.conf", NEW)

-- 3 MUTANT: no rollback copy.
local src = fs.read(PORT)
local mut = src:gsub('fs%.write%(TARGET %.%. "%.prev", cur%)', "-- (mutant: no rollback copy)")
if mut == src then
    T:arm("3 MUTANT applied", false, "the mutant did not apply")
else
    fs.write(S.rel .. "/mutant.lua", mut)
    T:arm("3 MUTANT a port that skips the rollback copy fails the parity", #parity(S.abs .. "/mutant.lua", "mut") > 0, "mutant passed")
end
T:finish()
