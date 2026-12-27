#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1235-rfub, order:2112-nlrf, order:2929-hn6f, spec:ci-release
-- @env PATH CARGO TILLANDSIAS_NATIVE_LINT_PLATFORM GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
-- @env-profile cargo macos-toolchain
-- @env-inherit CARGO_PROFILE_DEV_SPLIT_DEBUGINFO
--
-- attest-native-lint.lua — lint the cfg-gated platform crates NATIVELY, and only
-- on success record that as a `Native-Lint:` trailer on an empty commit.
-- (Port of scripts/attest-native-lint.sh, order 2929-hn6f.)
--
-- The ONLY writer of the attestation scripts/lua/check-native-lint-attested.lua
-- requires at relay time. Writing the trailer by hand is the claim without a run
-- that this exists to prevent. It is bound to the LINTED CONTENT (the crate's
-- subtree sha), so a later edit makes it stale.
--
-- Run on the crate's own platform, on a clean, committed tree:
--   tillandsias-plan script run scripts/lua/attest-native-lint.lua
--
--   ok:attest-native-lint:<pkg>=<tree>[ ...]           commit added with trailers
--   ok:attest-native-lint:nothing-to-attest            no gated crate for this platform
--   refused:attest-native-lint:dirty-tree              (rc 2) lint what is committed
--   refused:attest-native-lint:no-host                 (rc 2) no host name; NO commit
--   could-not-run:attest-native-lint:no-gated-crate-list (rc 3)
--   failed:attest-native-lint:<pkg>:rc=<n>             (rc 1) clippy failed; NO commit
-- The runner's verdict grammar has no `failed:`, so that line is followed by
-- violation:attest-native-lint:failed. Callers read the failed: line.
--
-- CARGO overrides the cargo binary (the fixtures stub it). The caller's
-- RUSTUP_TOOLCHAIN, RUSTFLAGS and RUSTC_WRAPPER do not reach clippy (the runner
-- withholds them), so the lint is always rust-toolchain.toml's. Clippy's output
-- is printed when it ends, not while it runs.
--
-- REF MODE (2112-nlrf). `--ref` writes the attestation as a ref instead:
--     refs/attest/native-lint/<tree-sha>
-- a parentless commit WHOSE TREE IS the linted subtree, with the same line in
-- its message. It verifies itself, survives a rebase or squash, and adds no
-- commit to a PR. `--push` also pushes the ref(s) to origin. `--at <commit>`
-- lints THAT commit's content (switch --detach, lint, switch back), which is how
-- a darwin host services a land-queue HOLD naming a merged subtree.
--   ok:attest-native-lint:ref:<pkg>=<tree>[ ...]        ref(s) written (and pushed)
--   ok:attest-native-lint:ref-exists:<pkg>=<tree>       already attested; no clippy run
--
-- KILLED DURING --at: nothing here runs after a signal, so the checkout stays
-- detached. The command that puts it back is printed before the switch.

local git = require "common.git"
local USAGE = "tillandsias-plan script run scripts/lua/attest-native-lint.lua"

local function getenv(k) local v = env.get(k); if v == "" then return nil end return v end
local function why(w, remedy) log.raw("  why: " .. w); log.raw("  remedy: " .. remedy) end

-- The runner keeps the caller's git identity from children; hand it on by name.
local IDENT = {}
for _, k in ipairs({ "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL" }) do
    IDENT[k] = getenv(k)
end
local function g(args, stdin) return git.run(args, { env = IDENT, stdin = stdin }) end
local function shout(r) if r.outcome ~= "ran" then log.raw(text.trim(r.stderr or "") .. " [" .. tostring(r.why) .. "]") end return r.outcome == "ran" end
local function out1(r) return r.outcome == "ran" and text.trim(r.stdout or "") or "" end

local REF, PUSH, AT = false, false, nil
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--ref" then REF = true
    elseif a == "--push" then PUSH = true
    elseif a == "--at" and arg[i + 1] and arg[i + 1] ~= "" then AT = arg[i + 1]; i = i + 1
    else
        why("an unknown argument would otherwise be ignored, and a mistyped --ref would write a commit instead",
            "use only --ref, --push and --at <commit> (see the header of scripts/lua/attest-native-lint.lua)")
        verdict.emit("refused:attest-native-lint:unknown-arg:" .. a, 2)
    end
    i = i + 1
end
if AT and not REF then
    why("--at lints another commit's content; only a ref can record that without a commit on this branch",
        "add --ref: " .. USAGE .. " -- --ref --push --at <commit>")
    verdict.emit("refused:attest-native-lint:at-needs-ref", 2)
end

local platform = getenv("TILLANDSIAS_NATIVE_LINT_PLATFORM")
if not platform then
    platform = text.trim(proc.run{ argv = { "uname", "-s" }, timeout_ms = 10000 }.stdout or ""):lower()
    if platform:find("^mingw") or platform:find("^msys") or platform:find("^cygwin") then platform = "windows" end
end

if g({ "diff", "--quiet" }).outcome ~= "ran" or g({ "diff", "--cached", "--quiet" }).outcome ~= "ran" then
    why("the attestation names committed content, and this tree has uncommitted changes",
        "commit (or stash) them, then re-run " .. USAGE)
    verdict.emit("refused:attest-native-lint:dirty-tree", 2)
end

-- Git Bash rejects `hostname -s` and the WSL builder has no hostname at all;
-- uname -n is POSIX. An empty host shifts every trailer field and the check can
-- never match it, so refuse rather than write one.
local host = require("common.mofull_host").node_name(arg[0])
if host == "" then host = text.trim(proc.run{ argv = { "hostname", "-s" }, timeout_ms = 10000 }.stdout or ""):lower() end
if host == "" then
    host = (text.trim(proc.run{ argv = { "uname", "-n" }, timeout_ms = 10000 }.stdout or ""):match("^[^.]*") or ""):lower()
end
if host == "" or host:find("%s") then
    why("no host name from agent-identity.sh, hostname -s or uname -n, and a trailer with an empty or split host field never matches its check",
        "make scripts/agent-identity.sh node-name answer on this host, then re-run " .. USAGE)
    verdict.emit("refused:attest-native-lint:no-host", 2)
end

local back
if AT then
    if out1(g({ "rev-parse", "--verify", "--quiet", AT .. "^{commit}" })) == "" then
        why("--at names no commit in this repository, so there is no content to lint",
            "fetch it first (git fetch origin <branch>), then pass the commit or origin/<branch>")
        verdict.emit("refused:attest-native-lint:at-unknown:" .. AT, 2)
    end
    local b = out1(g({ "symbolic-ref", "-q", "--short", "HEAD" }))
    back = b ~= "" and { "switch", "-q", b } or { "switch", "-q", "--detach", out1(g({ "rev-parse", "HEAD" })) }
    log.raw("attest-native-lint: switching to " .. AT .. "; if this is killed, go back with: git " .. table.concat(back, " "))
    if not shout(g({ "switch", "-q", "--detach", AT })) then
        why("this checkout could not switch to " .. AT .. " to lint its content (git's message is above)",
            "resolve what git names (usually an untracked file in the way), then re-run")
        verdict.emit("refused:attest-native-lint:at-switch-failed:" .. AT, 2)
    end
end

-- A ref is valid only if its commit's tree IS the subtree it is named for and
-- its message carries this platform's Native-Lint line for this path.
local function ref_valid(path, tree)
    local r = "refs/attest/native-lint/" .. tree
    if out1(g({ "rev-parse", "--verify", "--quiet", r .. "^{tree}" })) ~= tree then return false end
    local want = platform .. " " .. path .. "=" .. tree .. " "
    for _, l in ipairs(text.lines(out1(g({ "log", "-1", "--format=%B", r })))) do
        local rest = l:match("^Native%-Lint: [^ ]+ (.*)$")
        if rest and rest:sub(1, #want) == want then return true end
    end
    return false
end

-- Returns the verdict lines in order and the exit code. It never exits itself,
-- so the checkout is put back on every path (below).
local function run()
    -- The gated-crate list has ONE source, the checker. No list refuses: an
    -- empty one would attest nothing. arg[-1] is the binary running this.
    local l = proc.run{ argv = { arg[-1], "script", "run", "scripts/lua/check-native-lint-attested.lua", "--", "--list" }, timeout_ms = 60000 }
    local gated = {}
    for _, e in ipairs(text.lines(l.stdout or "")) do
        local path, pkg, want = e:match("^(crates/[^:]+):([^:]+):(.+)$")
        if path then gated[#gated + 1] = { path = path, pkg = pkg, want = want } end
    end
    if #gated == 0 then
        why("scripts/lua/check-native-lint-attested.lua --list named no gated crate (" .. text.trim(l.stderr or "") .. ")",
            "run that command by hand and fix what it reports, then re-run")
        return { "could-not-run:attest-native-lint:no-gated-crate-list" }, 3
    end

    local cargo = getenv("CARGO") or "cargo"
    local trailers, done, refs, exists = {}, {}, {}, {}
    for _, c in ipairs(gated) do
        local tree = c.want == platform and out1(g({ "rev-parse", "--verify", "--quiet", "HEAD:" .. c.path })) or ""
        local ref = "refs/attest/native-lint/" .. tree
        if tree == "" then -- another platform's crate, or not in this commit
        elseif REF and ref_valid(c.path, tree) then
            refs[#refs + 1] = ref
            exists[#exists + 1] = c.pkg .. "=" .. tree
        else
            log.raw("attest-native-lint: " .. cargo .. " clippy -p " .. c.pkg .. " --all-targets -- -D warnings")
            -- no deadline: a cold clippy on a Mac builds every dependency
            local r = proc.run{ argv = { cargo, "clippy", "-p", c.pkg, "--all-targets", "--", "-D", "warnings" }, timeout_ms = 0 }
            log.raw((r.stdout or "") .. (r.stderr or ""))
            if r.status ~= "exited" or r.code ~= 0 then
                return { "failed:attest-native-lint:" .. c.pkg .. ":rc=" .. tostring(r.code or r.status), "violation:attest-native-lint:failed" }, 1
            end
            local line = "Native-Lint: " .. host .. " " .. platform .. " " .. c.path .. "=" .. tree .. " clippy-all-targets-D-warnings"
            if REF then
                local m = g({ "commit-tree", tree }, "native-lint: " .. platform .. " clippy --all-targets -D warnings ok (" .. host .. ")\n\n" .. line .. "\n")
                if not shout(m) then return { "failed:attest-native-lint:commit-tree", "violation:attest-native-lint:failed" }, 1 end
                if not shout(g({ "update-ref", ref, out1(m) })) then
                    return { "failed:attest-native-lint:update-ref", "violation:attest-native-lint:failed" }, 1
                end
                refs[#refs + 1] = ref
            else
                trailers[#trailers + 1] = "--trailer"
                trailers[#trailers + 1] = line
            end
            done[#done + 1] = c.pkg .. "=" .. tree
        end
    end

    if REF then
        if PUSH and #refs > 0 then
            local a = { "push", "-q", "origin" }
            for _, r in ipairs(refs) do a[#a + 1] = r .. ":" .. r end
            if not shout(g(a)) then return { "failed:attest-native-lint:push", "violation:attest-native-lint:failed" }, 1 end
        end
        local v = {}
        if #done > 0 then v[#v + 1] = "ok:attest-native-lint:ref:" .. table.concat(done, " ") end
        if #exists > 0 then v[#v + 1] = "ok:attest-native-lint:ref-exists:" .. table.concat(exists, " ") end
        if #v == 0 then v[1] = "ok:attest-native-lint:nothing-to-attest" end
        return v, 0
    end
    if #done == 0 then return { "ok:attest-native-lint:nothing-to-attest" }, 0 end
    local a = { "commit", "-q", "--allow-empty", "-m", "native-lint: " .. platform .. " clippy --all-targets -D warnings ok (" .. host .. ")" }
    for _, t in ipairs(trailers) do a[#a + 1] = t end
    if not shout(g(a)) then return { "failed:attest-native-lint:commit", "violation:attest-native-lint:failed" }, 1 end
    return { "ok:attest-native-lint:" .. table.concat(done, " ") }, 0
end

local fine, lines, code = pcall(run)
if back and not shout(g(back)) then log.raw("attest-native-lint: the checkout was NOT put back; run: git " .. table.concat(back, " ")) end
if not fine then error(lines, 0) end
for n = 1, #lines - 1 do out.line(lines[n]) end
verdict.emit(lines[#lines], code)
