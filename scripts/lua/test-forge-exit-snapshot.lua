-- @env PATH HOME
-- @trace order:2968-dxfv
--
-- test-forge-exit-snapshot.lua — a forge that ends with unsaved work pushes it to a fresh work
-- ref before teardown, without touching the tree, and never changes the agent's exit status.
-- demon_attack 2026-12-19: a forge wrote a handoff and ~117 lines of fixes, never committed,
-- and teardown took them; the coordinator saved them by hand with `git stash create` + a push.
--
-- Real bare remote and clone; the agent is `true` or `false`. No forge, no podman.
--
--   1 DIRTY   tracked edits and an untracked file: pushed to work/forge-snapshot-*, the pushed tree
--             holds both, the tree and index are untouched, the agent's rc 1 is kept
--   2 CLEAN   nothing unsaved: note:forge-snapshot:clean and no new ref
--   3 UNPUSHED a commit no remote branch holds, clean tree: pushed
--   4 FAILED  the push is refused: note:forge-snapshot:failed:..., rc kept
--   5 WIRED   every agent launch in the forge entrypoints runs through forge-exit-snapshot
--             (red on trunk before 2968-dxfv: the agents were exec'd directly)
--   6 SECRETS an ignored file, a .env and a 6 MB binary stay out (the remote may be public):
--             skipped-sensitive:2, the ordinary new file is pushed
--   7 ONCE    the same tree at a second exit is not pushed again (the mirror never deletes refs)
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-exit-snapshot.lua
-- Verdict: ok:forge-exit-snapshot:<n> arms | violation:forge-exit-snapshot:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-exit-snapshot")
local ROOT = fixture.repo_root()
local SNAP = ROOT .. "/images/default/forge-exit-snapshot.sh"

local function git(dir, ...)
    local r = T:run{ "git", "-C", dir, ... }
    return text.trim(r.stdout or ""), r.code
end

local function world(tag)
    local remote = T:scratch(tag .. "-remote")
    T:must{ "git", "init", "-q", "--bare", "-b", "main", remote.abs }
    local w = T:git_repo(tag)
    T:must{ "git", "-C", w.abs, "remote", "add", "origin", remote.abs }
    T:must{ "git", "-C", w.abs, "push", "-q", "origin", "main" }
    T:must{ "git", "-C", w.abs, "fetch", "-q", "origin" }
    return w, remote
end

local function snapshot(dir, agent)
    return T:run{ SNAP, "--", agent, env = { TILLANDSIAS_FORGE_SNAPSHOT_DIR = dir } }
end

local function refs(remote)
    return (git(remote, "for-each-ref", "--format=%(refname)", "refs/heads/work/"))
end

-- 1 DIRTY
do
    local w, remote = world("dirty")
    fs.write(w.rel .. "/README", "fixture\nhandoff edit\n")
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local st_before = git(w.abs, "status", "--porcelain")
    local r = snapshot(w.abs, "false")
    local st_after = git(w.abs, "status", "--porcelain")
    local ref = (r.stderr or ""):match("note:forge%-snapshot:pushed:(work/forge%-snapshot%-[%w%-]+):%x+")
    local files = ref and git(remote.abs, "ls-tree", "--name-only", "refs/heads/" .. ref) or ""
    local readme = ref and git(remote.abs, "show", "refs/heads/" .. ref .. ":README") or ""
    T:arm("1 DIRTY unsaved work is pushed to a fresh work ref, tree untouched, rc kept",
        r.code == 1 and ref ~= nil and files:find("HANDOFF.md", 1, true) and readme:find("handoff edit", 1, true)
            and st_before == st_after,
        "rc=" .. tostring(r.code) .. " ref=" .. tostring(ref) .. " files=" .. files
            .. " status " .. st_before .. " -> " .. st_after .. " stderr=" .. tostring(r.stderr))
end

-- 2 CLEAN
do
    local w, remote = world("clean")
    local r = snapshot(w.abs, "true")
    T:arm("2 CLEAN nothing unsaved: clean, no ref",
        r.code == 0 and (r.stderr or ""):find("note:forge-snapshot:clean", 1, true) and refs(remote.abs) == "",
        "rc=" .. tostring(r.code) .. " refs=" .. refs(remote.abs) .. " stderr=" .. tostring(r.stderr))
end

-- 3 UNPUSHED
do
    local w, remote = world("unpushed")
    fs.write(w.rel .. "/fix.txt", "fix\n")
    T:must{ "git", "-C", w.abs, "add", "fix.txt" }
    T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "local only" }
    local r = snapshot(w.abs, "true")
    local ref = (r.stderr or ""):match("note:forge%-snapshot:pushed:(work/forge%-snapshot%-[%w%-]+):%x+")
    local files = ref and git(remote.abs, "ls-tree", "--name-only", "refs/heads/" .. ref) or ""
    T:arm("3 UNPUSHED a commit no remote holds is pushed",
        r.code == 0 and ref ~= nil and files:find("fix.txt", 1, true),
        "rc=" .. tostring(r.code) .. " stderr=" .. tostring(r.stderr))
end

-- 4 FAILED
do
    local w = world("failed")
    T:must{ "git", "-C", w.abs, "remote", "set-url", "origin", w.abs .. "/no-such-remote" }
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local r = snapshot(w.abs, "false")
    T:arm("4 FAILED a refused push is named, rc kept",
        r.code == 1 and (r.stderr or ""):find("note:forge-snapshot:failed:push-refused-or-timed-out:", 1, true),
        "rc=" .. tostring(r.code) .. " stderr=" .. tostring(r.stderr))
end

-- 5 WIRED
do
    local bad = {}
    for _, f in ipairs{ "opencode", "claude", "codex", "antigravity", "copilot" } do
        local p = "images/default/entrypoint-forge-" .. f .. ".sh"
        local body = fs.read(p) or ""
        local n = 0
        for line in body:gmatch("[^\n]+") do
            if line:match("^%s*exec ") then
                n = n + 1
                if not line:find("/usr/local/bin/forge-exit-snapshot -- ", 1, true) then bad[#bad + 1] = p .. ": " .. line end
            end
        end
        if n == 0 then bad[#bad + 1] = p .. ": no exec line" end
    end
    local cf = fs.read("images/default/Containerfile") or ""
    if not cf:find("COPY forge-exit-snapshot.sh /usr/local/bin/forge-exit-snapshot", 1, true) then
        bad[#bad + 1] = "Containerfile: forge-exit-snapshot not installed"
    end
    T:arm("5 WIRED every agent launch runs through forge-exit-snapshot", #bad == 0, table.concat(bad, "; "))
end

-- 6 SECRETS
do
    local w, remote = world("secrets")
    fs.write(w.rel .. "/.gitignore", "build/\n")
    T:must{ "git", "-C", w.abs, "add", ".gitignore" }
    T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "ignore" }
    T:must{ "git", "-C", w.abs, "push", "-q", "origin", "main" }
    T:must{ "git", "-C", w.abs, "fetch", "-q", "origin" }
    T:must{ "mkdir", "-p", w.abs .. "/build" }
    fs.write(w.rel .. "/build/out.bin", "ignored\n")
    fs.write(w.rel .. "/.env", "API_TOKEN=x\n")
    fs.write(w.rel .. "/render.bin", string.rep("x", 6 * 1024 * 1024))
    fs.write(w.rel .. "/notes.md", "work\n")
    local r = snapshot(w.abs, "true")
    local ref = (r.stderr or ""):match("note:forge%-snapshot:pushed:(work/forge%-snapshot%-[%w%-]+):%x+")
    local files = ref and git(remote.abs, "ls-tree", "-r", "--name-only", "refs/heads/" .. ref) or ""
    T:arm("6 SECRETS ignored, .env and oversize files stay out; the rest is pushed",
        ref ~= nil and files:find("notes.md", 1, true) and not files:find(".env", 1, true)
            and not files:find("render.bin", 1, true) and not files:find("out.bin", 1, true)
            and (r.stderr or ""):find("note:forge-snapshot:skipped-sensitive:2", 1, true),
        "files=" .. files .. " stderr=" .. tostring(r.stderr))
end

-- 7 ONCE
do
    local w, remote = world("once")
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local r1 = snapshot(w.abs, "true")
    local r2 = snapshot(w.abs, "true")
    local n = 0
    for _ in refs(remote.abs):gmatch("[^\n]+") do n = n + 1 end
    T:arm("7 ONCE the same tree is pushed once",
        (r1.stderr or ""):find("note:forge-snapshot:pushed:", 1, true)
            and (r2.stderr or ""):find("note:forge-snapshot:already-snapshotted:work/forge-snapshot-", 1, true) and n == 1,
        "refs=" .. n .. " second=" .. tostring(r2.stderr))
end

T:finish()
