-- @env PATH HOME
-- @trace order:2968-dxfv, order:2971-74u4
--
-- test-forge-exit-snapshot.lua — a forge that ends with unsaved work saves it to the enclave
-- mirror before teardown, without touching the tree, without credentials or oversize files, on
-- one forge-snapshot ref per session, bounded in time, and never changes the agent's exit status.
-- demon_attack 2026-12-19: a forge wrote a handoff and ~117 lines of fixes, never committed,
-- and teardown took them. memo's review (2026-12-19) found secrets and a 60 MB file pushed, an
-- unbounded ref per exit, and a 60 s push longer than the 30 s stop grace.
--
-- Real bare remote and clone; the agent is `true` or `false`. No forge, no podman.
--
--   1 DIRTY    tracked edits and an untracked file reach forge-snapshot/<host>/<day>-<session>; tree and
--              index untouched; the agent's rc 1 is kept
--   2 CLEAN    nothing unsaved: note:forge-snapshot:clean and no ref
--   3 UNPUSHED a commit no remote branch holds, clean tree: pushed
--   4 FAILED   the push is refused: note:forge-snapshot:failed:push-refused, rc kept
--   5 WIRED    every agent launch in the forge entrypoints runs through forge-exit-snapshot
--   6 SECRETS  an ignored file, .env, id_rsa, a file holding a ghp_ token and a 6 MB file stay out,
--              each named; the ordinary new file is pushed
--   7 ONE REF  the same tree again is not pushed; a changed tree fast-forwards the same ref
--   8 BOUNDED  a remote that hangs: failed:timed-out within the cap, rc kept
--   9 DETACHED a detached HEAD with edits is saved
--  10 COMMIT   a token in an unpushed commit, since replaced, is in no object the remote holds
--  11 BINARY   a token inside a binary file is found (grep -a) and the file left out
--  12..16      memo's third round, each checked over EVERY object the remote holds: a committed,
--              unchanged secret file; a token in a commit message; a binary blob in a commit; a
--              secret only in a merge resolution; a branch that was never pushed
--  17 SNAPSHOT-ONLY the host's `podman exec ... --snapshot-only` saves to the same session ref with
--              the same filter, exits 0, and a missing project dir is a named no-op (2971-74u4)
--  18 DAY      the session's day comes from the day file written at its start, so a session crossing
--              midnight keeps one ref; the host's --snapshot-only reads the same file
--  (Unpushed commits are never carried; their content is saved as one filtered commit.)
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-exit-snapshot.lua
-- Verdict: ok:forge-exit-snapshot:<n> arms | violation:forge-exit-snapshot:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-exit-snapshot")
local ROOT = fixture.repo_root()
local SNAP = ROOT .. "/images/default/forge-exit-snapshot.sh"
local PUSHED = "note:forge%-snapshot:pushed:(forge%-snapshot/[%w%._/%-]+):(%x+)"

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

local function snapshot(dir, agent, extra)
    local env = { TILLANDSIAS_FORGE_SNAPSHOT_DIR = dir, TILLANDSIAS_FORGE_SNAPSHOT_HOST = "yoga",
        TILLANDSIAS_FORGE_SNAPSHOT_LABEL = "s1", TILLANDSIAS_FORGE_SNAPSHOT_DAY = "20261219" }
    for k, v in pairs(extra or {}) do env[k] = v end
    local t0 = time.now_ms()
    local r = T:run{ SNAP, "--", agent, env = env, timeout_ms = 60000 }
    r.ms = time.now_ms() - t0
    return r
end

local function refs(remote)
    return (git(remote, "for-each-ref", "--format=%(refname)", "refs/heads/forge-snapshot/"))
end

local function nrefs(remote)
    local n = 0
    for _ in refs(remote):gmatch("[^\n]+") do n = n + 1 end
    return n
end

-- 1 DIRTY
do
    local w, remote = world("dirty")
    fs.write(w.rel .. "/README", "fixture\nhandoff edit\n")
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local st_before = git(w.abs, "status", "--porcelain")
    local idx_before = git(w.abs, "ls-files", "-s")
    local r = snapshot(w.abs, "false")
    local ref = (r.stderr or ""):match(PUSHED)
    local files = ref and git(remote.abs, "ls-tree", "--name-only", "refs/heads/" .. ref) or ""
    local readme = ref and git(remote.abs, "show", "refs/heads/" .. ref .. ":README") or ""
    T:arm("1 DIRTY unsaved work reaches the session's snapshot ref, tree and index untouched, rc kept",
        r.code == 1 and ref == "forge-snapshot/yoga/20261219-s1" and files:find("HANDOFF.md", 1, true)
            and readme:find("handoff edit", 1, true) and st_before == git(w.abs, "status", "--porcelain")
            and idx_before == git(w.abs, "ls-files", "-s"),
        "rc=" .. tostring(r.code) .. " ref=" .. tostring(ref) .. " files=" .. files .. " stderr=" .. tostring(r.stderr))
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
    local ref = (r.stderr or ""):match(PUSHED)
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
        r.code == 1 and (r.stderr or ""):find("note:forge-snapshot:failed:push-refused:", 1, true),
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
    fs.write(w.rel .. "/.env", "API=1\n")
    fs.write(w.rel .. "/id_rsa", "-----BEGIN OPENSSH PRIVATE KEY-----\nx\n")
    fs.write(w.rel .. "/config.txt", "token: ghp_" .. string.rep("A", 36) .. "\n")
    fs.write(w.rel .. "/render.bin", string.rep("x", 6 * 1024 * 1024))
    fs.write(w.rel .. "/notes.md", "work\n")
    local r = snapshot(w.abs, "true")
    local e = r.stderr or ""
    local ref = e:match(PUSHED)
    local files = ref and git(remote.abs, "ls-tree", "-r", "--name-only", "refs/heads/" .. ref) or ""
    local function out(f) return not files:find(f, 1, true) end
    T:arm("6 SECRETS ignored, credential-named, token-holding and oversize files stay out, each named",
        ref ~= nil and files:find("notes.md", 1, true) and out(".env") and out("id_rsa") and out("config.txt")
            and out("render.bin") and out("out.bin")
            and e:find("skipped:name:.env", 1, true) and e:find("skipped:name:id_rsa", 1, true)
            and e:find("skipped:content:config.txt", 1, true) and e:find("skipped:size:render.bin", 1, true),
        "files=" .. files .. " stderr=" .. e)
end

-- 7 ONE REF
do
    local w, remote = world("once")
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local r1 = snapshot(w.abs, "true")
    local r2 = snapshot(w.abs, "true")
    local first = git(remote.abs, "rev-parse", "refs/heads/forge-snapshot/yoga/20261219-s1")
    fs.write(w.rel .. "/HANDOFF.md", "next steps, more\n")
    local r3 = snapshot(w.abs, "true")
    local second = git(remote.abs, "rev-parse", "refs/heads/forge-snapshot/yoga/20261219-s1")
    local _, ff = git(remote.abs, "merge-base", "--is-ancestor", first, second)
    T:arm("7 ONE REF the same tree is not pushed again; a change fast-forwards the one ref",
        (r1.stderr or ""):find("pushed:", 1, true)
            and (r2.stderr or ""):find("note:forge-snapshot:already-snapshotted:forge-snapshot/yoga/20261219-s1", 1, true)
            and (r3.stderr or ""):find("pushed:", 1, true) and first ~= second and ff == 0 and nrefs(remote.abs) == 1,
        "refs=" .. nrefs(remote.abs) .. " ff=" .. tostring(ff) .. " second=" .. tostring(r2.stderr) .. " third=" .. tostring(r3.stderr))
end

-- 8 BOUNDED
do
    local w = world("bounded")
    T:must{ "git", "-C", w.abs, "remote", "set-url", "origin", "ext::sleep 30" }
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local r = snapshot(w.abs, "false", { TILLANDSIAS_FORGE_SNAPSHOT_TIMEOUT = "2", GIT_ALLOW_PROTOCOL = "ext" })
    T:arm("8 BOUNDED a hanging remote ends in failed:timed-out within the cap, rc kept",
        r.code == 1 and (r.stderr or ""):find("note:forge-snapshot:failed:timed-out", 1, true) and r.ms < 10000,
        "rc=" .. tostring(r.code) .. " ms=" .. tostring(r.ms) .. " stderr=" .. tostring(r.stderr))
end

-- 9 DETACHED
do
    local w, remote = world("detached")
    T:must{ "git", "-C", w.abs, "checkout", "-q", "--detach" }
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local r = snapshot(w.abs, "true")
    local ref = (r.stderr or ""):match(PUSHED)
    T:arm("9 DETACHED a detached HEAD's edits are saved",
        ref ~= nil and nrefs(remote.abs) == 1, "stderr=" .. tostring(r.stderr))
end

-- Every object the remote holds, as text: a leak is a token anywhere in it.
local function leaked(remote, tok)
    local r = T:run{ "git", "-C", remote, "cat-file", "--batch-all-objects", "--batch" }
    return ((r.stdout or "") .. ""):find(tok, 1, true) ~= nil
end

-- A world with one unpushed commit made by `commit(w)`; returns the snapshot run.
local function unpushed_world(tag, commit)
    local w, remote = world(tag)
    commit(w)
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    return w, remote, snapshot(w.abs, "true")
end

-- 10 COMMIT
do
    local tok = "ghp_" .. string.rep("B", 36)
    local _, remote, r = unpushed_world("commit", function(w)
        fs.write(w.rel .. "/conf.yaml", "token: " .. tok .. "\n")
        T:must{ "git", "-C", w.abs, "add", "conf.yaml" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "oops" }
        fs.write(w.rel .. "/conf.yaml", "token: from-env\n")
    end)
    T:arm("10 COMMIT a token in an unpushed commit, since replaced, is in no pushed object",
        (r.stderr or ""):match(PUSHED) ~= nil and not leaked(remote.abs, tok)
            and (r.stderr or ""):find("unpushed-commits-flattened:1:", 1, true),
        "stderr=" .. tostring(r.stderr))
end

-- 11 BINARY
do
    local w, remote = world("binary")
    fs.write(w.rel .. "/blob.bin", "\0\1\2 ghp_" .. string.rep("C", 36) .. " \0\3")
    fs.write(w.rel .. "/notes.md", "work\n")
    local r = snapshot(w.abs, "true")
    local ref = (r.stderr or ""):match(PUSHED)
    local files = ref and git(remote.abs, "ls-tree", "-r", "--name-only", "refs/heads/" .. ref) or ""
    T:arm("11 BINARY a token inside a binary file is found and the file left out",
        ref ~= nil and not files:find("blob.bin", 1, true) and (r.stderr or ""):find("skipped:content:blob.bin", 1, true),
        "files=" .. files .. " stderr=" .. tostring(r.stderr))
end

-- 12 COMMITTED a secret file committed unpushed and left unchanged is filtered against the base
do
    local tok = "ghp_" .. string.rep("D", 36)
    local _, remote, r = unpushed_world("committed", function(w)
        fs.write(w.rel .. "/notes.txt", "key " .. tok .. "\n")
        fs.write(w.rel .. "/.env", "X=1\n")
        T:must{ "git", "-C", w.abs, "add", "notes.txt", ".env" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "add notes" }
    end)
    local e = r.stderr or ""
    local ref = e:match(PUSHED)
    local files = ref and git(remote.abs, "ls-tree", "-r", "--name-only", "refs/heads/" .. ref) or ""
    T:arm("12 COMMITTED committed-but-unpushed secret files are filtered and leak nowhere",
        ref ~= nil and not leaked(remote.abs, tok) and not files:find(".env", 1, true)
            and e:find("skipped:content:notes.txt", 1, true) and e:find("skipped:name:.env", 1, true),
        "files=" .. files .. " stderr=" .. e)
end

-- 13 MESSAGE a token in an unpushed commit's MESSAGE is not carried
do
    local tok = "ghp_" .. string.rep("E", 36)
    local _, remote, r = unpushed_world("message", function(w)
        fs.write(w.rel .. "/a.txt", "a\n")
        T:must{ "git", "-C", w.abs, "add", "a.txt" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "use " .. tok }
    end)
    T:arm("13 MESSAGE a token in an unpushed commit message reaches no pushed object",
        (r.stderr or ""):match(PUSHED) ~= nil and not leaked(remote.abs, tok), "stderr=" .. tostring(r.stderr))
end

-- 14 BINARY-COMMIT a token in a binary blob inside an unpushed commit
do
    local tok = "ghp_" .. string.rep("F", 36)
    local _, remote, r = unpushed_world("bincommit", function(w)
        fs.write(w.rel .. "/b.bin", "\0\1 " .. tok .. " \0")
        T:must{ "git", "-C", w.abs, "add", "b.bin" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "bin" }
    end)
    T:arm("14 BINARY-COMMIT a token in a committed binary reaches no pushed object",
        (r.stderr or ""):match(PUSHED) ~= nil and not leaked(remote.abs, tok), "stderr=" .. tostring(r.stderr))
end

-- 15 MERGE a secret introduced only by an unpushed merge's resolution
do
    local tok = "ghp_" .. string.rep("G", 36)
    local _, remote, r = unpushed_world("merge", function(w)
        T:must{ "git", "-C", w.abs, "checkout", "-q", "-b", "side" }
        fs.write(w.rel .. "/m.txt", "side\n")
        T:must{ "git", "-C", w.abs, "add", "m.txt" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "side" }
        T:must{ "git", "-C", w.abs, "checkout", "-q", "main" }
        fs.write(w.rel .. "/m.txt", "main\n")
        T:must{ "git", "-C", w.abs, "add", "m.txt" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "main" }
        T:run{ "git", "-C", w.abs, "merge", "-q", "side" }
        fs.write(w.rel .. "/m.txt", "resolved " .. tok .. "\n")
        T:must{ "git", "-C", w.abs, "add", "m.txt" }
        T:must{ "git", "-C", w.abs, "commit", "-q", "--no-edit" }
    end)
    T:arm("15 MERGE a secret only in a merge resolution reaches no pushed object",
        (r.stderr or ""):match(PUSHED) ~= nil and not leaked(remote.abs, tok), "stderr=" .. tostring(r.stderr))
end

-- 16 NEVER-PUSHED an orphan branch no remote shares any history with
do
    local tok = "ghp_" .. string.rep("H", 36)
    local w, remote = world("orphan")
    T:must{ "git", "-C", w.abs, "checkout", "-q", "--orphan", "fresh" }
    fs.write(w.rel .. "/s.txt", "s " .. tok .. "\n")
    T:must{ "git", "-C", w.abs, "add", "-A" }
    T:must{ "git", "-C", w.abs, "commit", "-q", "-m", "fresh" }
    local r = snapshot(w.abs, "true")
    local e = r.stderr or ""
    T:arm("16 NEVER-PUSHED a branch with no pushed ancestor is a root snapshot, filtered, nothing leaked",
        e:match(PUSHED) ~= nil and not leaked(remote.abs, tok)
            and e:find("unpushed-commits-flattened:1:no-pushed-ancestor", 1, true),
        "stderr=" .. e)
end

-- 17 SNAPSHOT-ONLY
do
    local w, remote = world("only")
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    fs.write(w.rel .. "/.env", "X=1\n")
    local env = { TILLANDSIAS_FORGE_SNAPSHOT_DIR = w.abs, TILLANDSIAS_FORGE_SNAPSHOT_HOST = "yoga",
        TILLANDSIAS_FORGE_SNAPSHOT_LABEL = "s1", TILLANDSIAS_FORGE_SNAPSHOT_DAY = "20261219" }
    local r = T:run{ SNAP, "--snapshot-only", env = env, timeout_ms = 60000 }
    local e = r.stderr or ""
    local ref = e:match(PUSHED)
    local files = ref and git(remote.abs, "ls-tree", "-r", "--name-only", "refs/heads/" .. ref) or ""
    local r2 = snapshot(w.abs, "true")
    local gone = T:run{ SNAP, "--snapshot-only", env = { TILLANDSIAS_FORGE_SNAPSHOT_DIR = w.abs .. "/gone" }, timeout_ms = 60000 }
    T:arm("17 SNAPSHOT-ONLY the host's exec saves the same ref, filtered; the wrapper then finds it done",
        r.code == 0 and ref == "forge-snapshot/yoga/20261219-s1" and files:find("HANDOFF.md", 1, true)
            and not files:find(".env", 1, true)
            and (r2.stderr or ""):find("already-snapshotted:forge-snapshot/yoga/20261219-s1", 1, true)
            and gone.code == 0 and (gone.stderr or ""):find("note:forge-snapshot:failed:no-project-dir", 1, true),
        "rc=" .. tostring(r.code) .. " stderr=" .. e .. " second=" .. tostring(r2.stderr) .. " gone=" .. tostring(gone.stderr))
end

-- 18 DAY
do
    local w, remote = world("day")
    local dd = T:scratch("dayfile")
    fs.write(dd.rel .. "/day", "20261218\n")
    local dayfile = dd.abs .. "/day"
    fs.write(w.rel .. "/HANDOFF.md", "next steps\n")
    local env = { TILLANDSIAS_FORGE_SNAPSHOT_DIR = w.abs, TILLANDSIAS_FORGE_SNAPSHOT_HOST = "yoga",
        TILLANDSIAS_FORGE_SNAPSHOT_LABEL = "s1", TILLANDSIAS_FORGE_SNAPSHOT_DAY_FILE = dayfile }
    local r = T:run{ SNAP, "--snapshot-only", env = env, timeout_ms = 60000 }
    local ref = (r.stderr or ""):match(PUSHED)
    T:arm("18 DAY the ref carries the session's starting day from the day file",
        ref == "forge-snapshot/yoga/20261218-s1" and nrefs(remote.abs) == 1, "stderr=" .. tostring(r.stderr))
end

T:finish()
