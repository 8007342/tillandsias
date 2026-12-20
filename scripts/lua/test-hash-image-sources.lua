#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:776-cm74, order:2302-yqv5, spec:user-runtime-lifecycle
--
-- test-hash-image-sources.lua — canonical skills take part in the forge image
-- cache key. Ported from test-hash-image-sources.sh (2302-yqv5).
--
--   1 POLICY    the squash-new layer policy is in the cache key
--   2 LOCATION  two checkouts of one commit hash the same
--   3 MODE      a STAGED executable bit moves the hash. Through the index on
--               purpose (776-cm74): the hasher reads `git ls-files -s`, so an
--               unstaged chmod rightly moves nothing, and this form also works
--               with core.fileMode=false.
--   4 LINK      a symlink-target change moves the hash
--   5 CONTENT   a skill's content change moves the hash
--   6, 7        an untracked, or an ignored, canonical skill is refused
--   8 CRLF      a CRLF worktree over an LF blob (what core.autocrlf=true leaves)
--               does NOT move the hash
--   9 CONTROL   a real staged change does, or arm 8 would pass on a hasher that
--               ignores content
--  10 GIT       a git that cannot list the sources is refused: read as an empty list
--               it answered no-sources, which became the image's tag (2924-5j9m)
--  11 NONE      an image directory with no source files is refused, not hashed
--  12 PLAIN     outside git the files are hashed themselves: the value the .sh gave
--  13 NO PLAN   build-image.sh's own hash, for a checkout with no plan binary, is
--               the same value for every image here and for a plain tree, and
--               refuses what the Lua refuses. The function is taken from the script.
--
-- Arms 4 and 5 compare with the hash taken BEFORE arm 3, as the .sh did, but
-- arm 3's staged mode stays in the index there, so either would pass on the mode
-- alone. Here each is compared with the hash taken just before it, staged.
--
-- Verdict: ok:hash-image-sources:<n> arms | violation:hash-image-sources:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("hash-image-sources")
local ROOT = fixture.repo_root()
local HASHER = ROOT .. "/scripts/lua/hash-image-sources.lua"
local PLAN = fixture.plan_binary()
if not PLAN then T:refuse("no-plan-binary", "the hasher is Lua") end
local R = T:git_repo("repo")
local W = T:scratch("clone")
local function git(...) return T:must{ "git", "-C", R.abs, ... } end
local function put(f, s) fs.write(R.rel .. "/" .. f, s) end
local function hash_rc(root, name, dir)
    local r = T:run{ PLAN, "script", "run", HASHER, "--", name or "forge", root .. "/images/" .. (dir or "default"), root }
    local v = text.trim(r.stdout or "")
    return r.code, v:match("^ok:image%-sources:(%x+)$") or v, r.stderr or ""
end
local function hash(root)
    local rc, h, e = hash_rc(root or R.abs)
    if rc ~= 0 or h == "" then T:refuse("hasher-failed", "rc=" .. tostring(rc) .. " " .. e) end
    return h
end

for _, d in ipairs({ "images/default", "skills/meta", "cheatsheets", "cheatsheet-sources" }) do fs.mkdir(R.rel .. "/" .. d) end
put("images/default/Containerfile", "FROM scratch\n")
put("skills/meta/SKILL.md", "safe contract v1\n")
put("skills/meta/alternate.md", "alternate contract\n")
put("cheatsheets/test.md", "cheat\n")
put("cheatsheet-sources/test.md", "source\n")
put(".gitignore", "*.tmp\n")
-- A link blob through the index, so a host without symlinks still has one.
local function link(to)
    local r = T:run{ "git", "-C", R.abs, "hash-object", "-w", "--stdin", stdin = to }
    if r.code ~= 0 then T:refuse("hash-object", r.stderr) end
    git("update-index", "--add", "--cacheinfo", "120000," .. text.trim(r.stdout) .. ",skills/meta/current")
end
git("add", ".")
link("SKILL.md")
git("commit", "-qm", "baseline")
git("checkout", "-q", "--", "skills/meta/current")

T:arm("1 POLICY the squash-new policy is in the cache key", fs.read("lib/lua/common/image_sources.lua"):find("layer-policy:squash-new", 1, true) ~= nil, "absent")
local before = hash()
T:must{ "git", "clone", "-q", R.abs, W.abs .. "/clone" }
local c = hash(W.abs .. "/clone")
T:arm("2 LOCATION the hash does not depend on the checkout's location", c == before, before .. " vs " .. c)

T:must{ "chmod", "+x", R.abs .. "/skills/meta/SKILL.md" }
git("update-index", "--chmod=+x", "skills/meta/SKILL.md")
local mode = hash()
T:arm("3 MODE a staged executable bit moves the hash", mode ~= before, mode)

git("update-index", "--chmod=-x", "skills/meta/SKILL.md")
T:must{ "chmod", "-x", R.abs .. "/skills/meta/SKILL.md" }
local clean = hash()
link("alternate.md")
git("checkout", "-q", "--", "skills/meta/current")
local linked = hash()
T:arm("4 LINK a symlink-target change moves the hash", clean == before and linked ~= clean, "clean=" .. clean .. " linked=" .. linked)

link("SKILL.md")
git("checkout", "-q", "--", "skills/meta/current")
put("skills/meta/SKILL.md", "safe contract v2\n")
git("add", "skills/meta/SKILL.md")
local after = hash()
T:arm("5 CONTENT a canonical skill change moves the hash", after ~= before, after)

put("skills/meta/untracked.md", "untracked skill\n")
local rc = hash_rc(R.abs)
local _, o6, e6 = hash_rc(R.abs)
T:arm("6 UNTRACKED an untracked canonical skill is refused by name", rc == 1 and o6 == "refused:image-sources:forge" and e6:find("skills/meta/untracked.md", 1, true), "rc=" .. tostring(rc) .. " " .. e6)
T:must({ "rm", R.abs .. "/skills/meta/untracked.md" })
put("skills/meta/ignored.tmp", "ignored skill\n")
rc = hash_rc(R.abs)
T:arm("7 IGNORED an ignored canonical skill is refused", rc == 1, "rc=" .. tostring(rc))
T:must({ "rm", R.abs .. "/skills/meta/ignored.tmp" })

local base = hash()
put("images/default/Containerfile", "FROM scratch\r\n")
local crlf = hash()
T:arm("8 CRLF an unstaged CRLF worktree does not move the hash", crlf == base, base .. " vs " .. crlf)
git("checkout", "-q", "--", "images/default/Containerfile")
put("images/default/Containerfile", "FROM scratch\ngenuinely new line\n")
git("add", "images/default/Containerfile")
local real = hash()
T:arm("9 CONTROL a real staged change moves it", real ~= base, real)
local block, open = {}, false
for _, l in ipairs(text.lines(fs.read("scripts/build-image.sh"))) do
    if l:find("^_hash_sources_without_plan%(%)") then open = true end
    if open then block[#block + 1] = l; if l == "}" then break end end
end
if #block < 10 then T:refuse("no-fallback", "build-image.sh has no _hash_sources_without_plan") end
block = table.concat(block, "\n") .. '\n_hash_sources_without_plan "$@"\n'
local function bare(root, name, dir)
    local r = require("common.shell").run("hash-no-plan", block, { args = { name, root .. "/images/" .. dir, root } })
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end
local n13, bad13 = 0, {}
local function same(root, name, dir)
    local c1, h1, e1 = hash_rc(root, name, dir)
    local c2, h2, e2 = bare(root, name, dir)
    n13 = n13 + 1
    if c1 ~= 0 or c2 ~= 0 or h1 ~= h2 then bad13[#bad13 + 1] = name .. ": " .. c1 .. " " .. h1 .. e1 .. " / " .. c2 .. " " .. h2 .. e2 end
end
for _, l in ipairs(text.lines(T:must{ "git", "-C", ROOT, "ls-files", "images/*/Containerfile" }.stdout)) do
    local d = l:match("^images/([^/]+)/Containerfile$")
    if d then same(ROOT, d == "default" and "forge" or d, d) end
end
put("skills/meta/caf\195\169 x.md", "a name git quotes\n"); git("add", "skills")
same(R.abs, "forge", "default")
T:arm("13 NO PLAN build-image.sh's own hash is the same for every image", n13 > 10 and #bad13 == 0, n13 .. " compared; " .. table.concat(bad13, " | "))
put("skills/meta/untracked.md", "x\n")
local u1, _, ue = bare(R.abs, "forge", "default")
T:must({ "rm", R.abs .. "/skills/meta/untracked.md" })
put("skills/meta/ignored.tmp", "x\n")
local u2 = bare(R.abs, "forge", "default")
T:must({ "rm", R.abs .. "/skills/meta/ignored.tmp" })
T:arm("13 NO PLAN an untracked or ignored skill is refused there too", u1 ~= 0 and u2 ~= 0 and ue:find("untracked.md", 1, true), tostring(u1) .. " " .. tostring(u2) .. ue)

fs.write(R.rel .. "/.git/index", "garbage")
local gc, go = bare(R.abs, "forge", "default")
T:arm("13 NO PLAN a git that cannot list is refused there too, never no-sources", gc ~= 0 and go == "", tostring(gc) .. " " .. go)
local o, e
rc, o, e = hash_rc(R.abs)
T:arm("10 GIT a git that cannot list the sources is refused", rc == 1 and o == "refused:image-sources:forge" and e:find("git ls-files failed", 1, true), tostring(rc) .. " " .. o .. e)

T:must{ "git", "-C", W.abs .. "/clone", "rm", "-rq", "images/default" }
rc, o = hash_rc(W.abs .. "/clone", "other")
T:arm("11 NONE no source files is refused, not hashed", rc == 1 and o == "refused:image-sources:other", tostring(rc) .. " " .. o)

-- A malformed .git makes git answer "not a repository". The value is the one the
-- .sh printed for these bytes (trunk 430e9fa1d).
local O = T:scratch("plain")
fs.mkdir(O.rel .. "/images/x/sub")
fs.write(O.rel .. "/.git", "not a gitfile\n")
T:must{ "tee", O.abs .. "/images/x/b.bin", stdin = "a\0\255" }
T:must{ "tee", O.abs .. "/images/x/sub/a b", stdin = "hi\n" }
T:must{ "chmod", "755", O.abs .. "/images/x/b.bin" }
T:must{ "chmod", "644", O.abs .. "/images/x/sub/a b" }
rc, o, e = hash_rc(O.abs, "x", "x")
local plain = rc == 0 and o == "6822cceeccb61a51131474257c4a5baaaf92d0050b0789b4bf113a7ba1d1a666"
if not plain and not fixture.keeps_modes() then
    out.line("skip: 12 the value holds file modes, and this host keeps none (Windows)")
else
    T:arm("12 PLAIN outside git the bytes and modes are hashed, as before", plain, tostring(rc) .. " " .. o .. e)
end
T:must{ "ln", "-s", "b.bin", O.abs .. "/images/x/l" }
n13, bad13 = 0, {}
same(O.abs, "x", "x")
T:arm("13 NO PLAN a plain tree, with a link and raw bytes, hashes the same", #bad13 == 0, table.concat(bad13, " | "))
T:finish()
