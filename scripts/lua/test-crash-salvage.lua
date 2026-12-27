#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace spec:default-image, order:3104-qrz4 (change: forge-harness-crash-survival)
--
-- test-crash-salvage.lua — an agent that dies of SIGSEGV under images/default/codex-oauth-session.sh
-- leaves its unpushed commit and dirty tree in <project cache>/crash-salvage, and pushes nothing.
-- The lean forge lost ~16 minutes this way on 2026-12-27 (Copilot CLI 1.0.129, --rm container).
-- A stub vault helper; HOME, the project cache, the source tree and its upstream are all in scratch.
--
--   1 CRASH    a SEGV agent's unpushed commit is in a bundle that a clone of the upstream fetches
--   2 PATCH    the patch recreates the modified tracked file and the new untracked one
--   3 INDEX    the repository's own index is untouched (the patch went through a copy)
--   4 NOPUSH   the upstream's refs are what they were before the crash
--   5 STATUS   the wrapper still exits 139, the agent's own status
--   6 CLEAN    an agent that exits 0 leaves no crash-salvage directory   (negative control)
--   7 SHUTDOWN an agent ended by TERM (podman stop) leaves none either    (negative control)
--
-- Usage: tillandsias-plan script run scripts/lua/test-crash-salvage.lua
-- Verdict: ok:crash-salvage:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("crash-salvage")
local sh = require "common.shell"
local ROOT = fixture.repo_root()
if not fixture.which("git") then T:skip("no-git") end
local d = T:scratch()
fs.mkdir(d.rel .. "/bin")
local function put(f, body) fs.write(d.rel .. "/" .. f, body) end
put("bin/vault-helper", [==[
#!/usr/bin/env bash
case "$1" in digest) echo none ;; stale) exit 1 ;; *) exit 0 ;; esac
]==])
put("bin/agent-segv", [==[
#!/usr/bin/env bash
ulimit -c 0
kill -SEGV $$
]==])
put("bin/agent-clean", "#!/usr/bin/env bash\nexit 0\n")
put("bin/agent-term", "#!/usr/bin/env bash\nkill -TERM $$\n")
local SCRIPT = [==[
set -uo pipefail
R=$1; W="$PWD"
unset PROJECT_CACHE; for v in $(compgen -e); do case "$v" in TILLANDSIAS_*) unset "$v" ;; esac; done
chmod 755 bin/*
export HOME="$W/home" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME"
export TILLANDSIAS_CODEX_VAULT_HELPER="$W/bin/vault-helper" TILLANDSIAS_CODEX_STATE_HELPER="$W/no-state-helper"
export TILLANDSIAS_CODEX_RELOGIN_HELPER="$W/no-relogin" TILLANDSIAS_LIFECYCLE_LOG="$W/lifecycle.log"
export TILLANDSIAS_CRASH_SALVAGE_LIB="$R/images/default/lib-crash-salvage.sh" TILLANDSIAS_CRASH_SALVAGE_SRC="$W/src"
export TILLANDSIAS_FORGE_NAME=lean-forge TILLANDSIAS_OAUTH_POLL_SECS=0.05
SESSION="$R/images/default/codex-oauth-session.sh"
git init -q --bare upstream.git
git init -q -b main src/lean
cd src/lean
git remote add origin "$W/upstream.git"
printf 'one\n' >a.txt; git add a.txt; git commit -q -m pushed; git push -q origin main
printf 'two\n' >b.txt; git add b.txt; git commit -q -m unpushed-work
git rev-parse HEAD >"$W/unpushed.sha"
printf 'changed\n' >a.txt; printf 'new\n' >c.txt
cp .git/index "$W/index.before"
git -C "$W/upstream.git" for-each-ref >"$W/upstream.before"
cd "$W"
run() { # <name> <agent>
    rc=0; PROJECT_CACHE="$W/cache-$1" bash "$SESSION" -- "$W/bin/$2" </dev/null >"$1.log" 2>&1 || rc=$?
    echo "$rc" >"$1.rc"
}
run segv agent-segv
run clean agent-clean
run term agent-term
if cmp -s "$W/index.before" src/lean/.git/index; then echo same >index.state; else echo changed >index.state; fi
git -C upstream.git for-each-ref >upstream.after
salv=$(find "$W/cache-segv/crash-salvage/lean-forge" -mindepth 2 -maxdepth 2 -type d -name lean 2>/dev/null | head -n 1)
echo "$salv" >salvage.dir
if [ -n "$salv" ] && [ -f "$salv/unpushed.bundle" ]; then
    # The bundle holds only what no remote has, so it restores on top of a clone of the upstream.
    git clone -q upstream.git check-bundle 2>/dev/null
    git -C check-bundle fetch -q "$salv/unpushed.bundle" 'refs/heads/*:refs/remotes/salvage/*' 2>bundle.err \
        && git -C check-bundle cat-file -e "$(cat unpushed.sha)^{commit}" && echo yes >bundle.ok
fi
if [ -n "$salv" ] && [ -f "$salv/worktree.patch" ]; then
    git clone -q src/lean check-patch 2>/dev/null
    (cd check-patch && git checkout -q "$(cat "$W/unpushed.sha")" && git apply "$salv/worktree.patch" 2>"$W/patch.err" \
        && [ "$(cat a.txt)" = changed ] && [ "$(cat c.txt)" = new ] && echo yes >"$W/patch.ok")
fi
[ -e cache-clean/crash-salvage ] && echo present >clean.state || echo none >clean.state
[ -e cache-term/crash-salvage ] && echo present >term.state || echo none >term.state
exit 0
]==]
local r = sh.run("crash-salvage", SCRIPT, { args = { ROOT }, cwd = d.abs, strict = false, timeout_ms = 60000 })
if r.code ~= 0 then T:refuse("setup-failed", "rc=" .. tostring(r.code) .. " " .. (r.stderr or "")) end
local function read(f) return fs.exists(d.rel .. "/" .. f) and text.trim(fs.read(d.rel .. "/" .. f)) or "" end
local why = "segv.rc=" .. read("segv.rc") .. " dir=" .. read("salvage.dir") .. " " .. read("lifecycle.log") .. " " .. read("bundle.err") .. read("patch.err")
-- The premise: the agent really died of SEGV, and the tree really had work to lose.
if read("segv.rc") ~= "139" then T:refuse("premise", "the SEGV agent did not exit 139: " .. why) end
if read("unpushed.sha") == "" then T:refuse("premise", "no unpushed commit was made") end
T:arm("1 CRASH the unpushed commit is in a bundle git fetch accepts", read("bundle.ok") == "yes", why)
T:arm("2 PATCH the patch recreates the modified and the untracked file", read("patch.ok") == "yes", why)
T:arm("3 INDEX the repository's own index is untouched", read("index.state") == "same", read("index.state"))
T:arm("4 NOPUSH the upstream's refs did not move", read("upstream.before") == read("upstream.after"), read("upstream.after"))
T:arm("5 STATUS the wrapper still exits 139", read("segv.rc") == "139", why)
T:arm("6 CLEAN a clean exit leaves no crash-salvage", read("clean.rc") == "0" and read("clean.state") == "none", read("clean.rc") .. read("clean.state"))
T:arm("7 SHUTDOWN a TERM exit leaves no crash-salvage", read("term.rc") == "143" and read("term.state") == "none", read("term.rc") .. read("term.state"))
T:finish()
