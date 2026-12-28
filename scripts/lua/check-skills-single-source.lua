#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:methodology-accountability, order:631-wpkd, order:1255-rvr7, order:1247-amcu, order:2590-bauf, order:2913-w2di
-- @env PATH HOME SKILLS_CHECK_ROOT SKILLS_CHECK_RUNTIMES
--
-- check-skills-single-source.lua — canonical `skills/` is the single source of
-- truth; every runtime reaches a skill through a symlink into it (631-wpkd).
-- Ported from scripts/check-skills-single-source.sh (shell-to-lua debt); the
-- stdout verdicts are byte-identical.
--
-- WHY A CHECK AND NOT A CONVENTION. On 2026-08-09 an audit found thirteen
-- skills only under .claude/skills/, build-macos-tray among them, which agents
-- under opencode, codex or gemini simply did not have. It drifts both ways:
--   * a real directory where a symlink belongs = a second source of truth;
--   * a canonical skill missing from a runtime = a skill that host cannot see.
--
-- THE INDEX, NOT THE FILESYSTEM. `git ls-files -s` reports mode 120000 for a
-- symlink whatever the worktree materialised (a Windows checkout without
-- symlinks turns them into directories), and `git cat-file blob` gives the
-- TRACKED target every other host checks out.
--
-- THE POPULATION IS ASSERTED (1255-rvr7 hole A): every declared runtime must
-- carry a tracked skills tree, or it is refused by name. The declaration is
-- skills/RUNTIMES.txt when it exists, else the built-in list below.
--
-- EVERY LINK IS RESOLVED (1255-rvr7 holes B, C, D): the target must resolve,
-- inside this repo, to canonical skills/, and be tracked there. Divergent,
-- dangling and absolute targets are each refused.
--
-- A wholly-linked runtime tree (.gemini/skills -> ../skills, 1238-u84w) is the
-- strongest form of the property: a pass, once its target resolves.
--
-- Declared exceptions live in skills/HARNESS-SCOPED.txt (globs), with reasons.
--
-- AFFORDANCES (1247-amcu): every refusal goes through refuse(), which prints
-- the one stdout verdict and `  why:` / `  remedy:` on stderr. The fixture
-- scripts/lua/test-skills-single-source-affordances.lua pins that no
-- "violation:" literal appears outside a refuse() call.
--
-- Grammar (exactly one line on stdout):
--   ok:skills-single-source:<runtimes>:<canonical>
--   violation:second-source:<runtime>/<skill>
--   violation:missing-from-runtime:<runtime>/<skill>
--   violation:runtime-missing:... | violation:absolute-link-target:...
--   violation:link-leaves-canonical:... | violation:dangling-link:...
--   violation:unresolvable-link:...
--   skip:not-a-git-repo
-- Exit 0 on ok/skip, 1 on violation.
--
-- Usage: tillandsias-plan script run scripts/lua/check-skills-single-source.lua

local fixture = require "common.fixture"
local ROOT = env.get("SKILLS_CHECK_ROOT")
if ROOT == nil or ROOT == "" then ROOT = fixture.repo_root() end
local RT_OVERRIDE = env.get("SKILLS_CHECK_RUNTIMES") or ""
local BUILTIN = ".claude .opencode .codex .github .gemini"

local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "" }
local function git(...)
    local argv = { "git" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, cwd = ROOT, env = ENV, timeout_ms = 60000 })
end
local function lines(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then t[#t + 1] = l end end
    return t
end
-- fs is repo-confined; a root outside this checkout is read through cat.
local function read(rel)
    local ok, s = pcall(fs.read, ROOT .. "/" .. rel)
    if ok and s then return s end
    local r = proc.run({ argv = { "cat", "--", rel }, cwd = ROOT, env = ENV, timeout_ms = 10000 })
    if r.code == 0 then return r.stdout or "" end
    return nil
end

local function refuse(v, why, remedy)
    log.raw("  why: " .. why)
    log.raw("  remedy: " .. remedy)
    verdict.emit(v, 1)
end

local probe = proc.run({ argv = { "git", "rev-parse", "--git-dir" }, cwd = ROOT, env = ENV, timeout_ms = 10000 })
if probe.code ~= 0 then verdict.emit("skip:not-a-git-repo", 0) end

-- The declared runtime set.
local runtimes_src, decl_name = BUILTIN, "the built-in list in scripts/lua/check-skills-single-source.lua"
local rt_decl = read("skills/RUNTIMES.txt")
if RT_OVERRIDE ~= "" then
    runtimes_src, decl_name = RT_OVERRIDE, "SKILLS_CHECK_RUNTIMES"
elseif rt_decl then
    local kept = {}
    for _, l in ipairs(lines(rt_decl)) do
        if not l:match("^%s*#") and l:match("%S") then kept[#kept + 1] = l end
    end
    runtimes_src, decl_name = table.concat(kept, " "), "skills/RUNTIMES.txt"
end
local RUNTIMES = {}
for w in runtimes_src:gmatch("%S+") do RUNTIMES[#RUNTIMES + 1] = w end

-- HARNESS-SCOPED globs, converted to anchored Lua patterns.
local function glob_to_pattern(g)
    local p = g:gsub("[%^%$%(%)%%%.%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".")
    return "^" .. p .. "$"
end
local declared = {}
for _, l in ipairs(lines(read("skills/HARNESS-SCOPED.txt") or "")) do
    if l:sub(1, 1) ~= "#" then declared[#declared + 1] = glob_to_pattern(l) end
end
local function is_declared(name)
    for _, p in ipairs(declared) do if name:match(p) then return true end end
    return false
end

-- 2913-w2di: the index is listed ONCE, in git's own order, and every question below
-- is answered from that listing. It was one git process per question, 389 for 23
-- skills and 5 runtimes. AT[p] is every entry at or under p, as `ls-files -s -- p`
-- would list them.
local AT = {}
do
    local argv = { "ls-files", "-s", "--", "skills" }
    for _, d in ipairs(RUNTIMES) do argv[#argv + 1] = d .. "/skills" end
    for _, l in ipairs(lines(git(table.unpack(argv)).stdout)) do
        local mode, sha, path = l:match("^(%d+) (%x+) %d+\t(.*)$")
        if path then
            local e = { mode = mode, sha = sha, path = path }
            local p = path
            while p do
                AT[p] = AT[p] or {}
                AT[p][#AT[p] + 1] = e
                p = p:match("^(.*)/[^/]*$")
            end
        end
    end
end
local function at(path) return AT[path] or {} end

-- Every tracked link's target, from one `cat-file --batch`: sha -> text. A blob
-- git cannot read answers `<sha> missing` and gets no entry.
local TARGETS
local function link_target(sha)
    if TARGETS then return TARGETS[sha] end
    TARGETS = {}
    local shas = {}
    for _, d in ipairs(RUNTIMES) do
        for _, e in ipairs(at(d .. "/skills")) do
            if e.mode == "120000" then shas[#shas + 1] = e.sha end
        end
    end
    local r = proc.run({ argv = { "git", "cat-file", "--batch" }, cwd = ROOT, env = ENV, timeout_ms = 60000,
        stdin = table.concat(shas, "\n") .. "\n" })
    local out, pos = r.stdout or "", 1
    while pos <= #out do
        local nl = out:find("\n", pos, true)
        if not nl then break end
        local s, size = out:sub(pos, nl - 1):match("^(%x+) blob (%d+)$")
        pos = nl + 1
        if s then
            TARGETS[s] = out:sub(pos, pos + tonumber(size) - 1)
            pos = pos + tonumber(size) + 1
        end
    end
    return TARGETS[sha]
end

-- Canonical skills: first path segment under skills/, minus HARNESS-SCOPED.txt.
local canonical, seen = {}, {}
for _, e in ipairs(at("skills")) do
    local first = e.path:match("^skills/([^/]+)")
    if first and first ~= "HARNESS-SCOPED.txt" and not seen[first] then
        seen[first] = true; canonical[#canonical + 1] = first
    end
end
table.sort(canonical)
if #canonical == 0 then verdict.emit("skip:not-a-git-repo", 0) end

local function index_entry(path)  -- -> mode, sha (first tracked entry at or under path)
    local e = at(path)[1]
    if not e then return nil end
    return e.mode, e.sha, e.path
end

local function normalise(dir, target)
    if target:sub(1, 1) == "/" then return "ABSOLUTE" end
    local parts = {}
    for seg in (dir .. "/" .. target):gmatch("[^/]+") do
        if seg == ".." then parts[#parts] = nil
        elseif seg ~= "." then parts[#parts + 1] = seg end
    end
    return table.concat(parts, "/")
end

local function assert_resolves(link)
    local mode, sha = index_entry(link)
    local t = mode == "120000" and link_target(sha) or nil
    if not t then
        refuse("violation:unresolvable-link:" .. link .. " — tracked as a symlink but its target could not be read from the index",
            "git ls-files -s says " .. link .. " is a symlink, but its target blob could not be read",
            "run git fsck, or re-create the link: git rm --cached " .. link .. " && ln -sfn <relative path into skills/> " .. link .. " && git add " .. link)
    end
    local dir = link:match("^(.*)/[^/]*$") or "."
    local res = normalise(dir, t)
    if res == "ABSOLUTE" then
        refuse("violation:absolute-link-target:" .. link .. " -> " .. t .. " — an absolute target resolves on the author's host and nowhere else, including inside the builder toolbox where the gate runs",
            link .. " points at an absolute path, which only exists on the host that made it",
            "make it relative into canonical skills/ (e.g. ln -sfn ../../skills/<name> " .. link .. ") and git add it")
    end
    if not (res == "skills" or res:sub(1, 7) == "skills/") then
        refuse("violation:link-leaves-canonical:" .. link .. " -> " .. t .. " (resolves to '" .. res .. "') — a runtime skills link must reach canonical skills/, or it is a second source wearing a symlink",
            link .. " resolves outside canonical skills/, so the runtime reads a second copy that can drift",
            "point it into skills/ (ln -sfn ../../skills/<name> " .. link .. "), or move the content into skills/ and link to it")
    end
    if #at(res) == 0 then
        refuse("violation:dangling-link:" .. link .. " -> " .. t .. " (resolves to '" .. res .. "') — nothing is tracked there, so every skill it claims to reach is unreachable",
            link .. " resolves to " .. res .. ", where nothing is tracked",
            "restore the target under skills/, or fix the link to a tracked skills/ path")
    end
end

local runtime_count = 0
for _, d in ipairs(RUNTIMES) do
    if #at(d .. "/skills") == 0 then
        refuse("violation:runtime-missing:" .. d .. "/skills — declared in " .. decl_name .. " but nothing is tracked there. Restore it, or remove it from the declaration deliberately.",
            d .. " is a declared runtime but no skills tree is tracked under it, so either a deletion nobody meant or a declaration nobody updated",
            "restore " .. d .. "/skills, or remove " .. d .. " from " .. decl_name .. " on purpose")
    end
    runtime_count = runtime_count + 1

    -- Direction 1: a real entry where a symlink belongs.
    local firsts, fseen = {}, {}
    for _, e in ipairs(at(d .. "/skills")) do
        if e.mode ~= "120000" then
            local rest = e.path:sub(#d + 9)  -- strip "<d>/skills/"
            local first = rest:match("^([^/]+)")
            if first and not fseen[first] then fseen[first] = true; firsts[#firsts + 1] = first end
        end
    end
    table.sort(firsts)
    for _, entry in ipairs(firsts) do
        if not is_declared(entry) then
            refuse("violation:second-source:" .. d .. "/skills/" .. entry,
                d .. "/skills/" .. entry .. " is a real file or directory, so that runtime carries its own copy beside canonical skills/",
                "move it to skills/" .. entry .. " (if new) and replace it with a link: git rm -r --cached " .. d .. "/skills/" .. entry .. " && ln -s ../../skills/" .. entry .. " " .. d .. "/skills/" .. entry .. " && git add " .. d .. "/skills/" .. entry)
        end
    end

    -- A wholly-linked runtime tree satisfies direction 2 by construction (1238-u84w).
    local mode, _, path = index_entry(d .. "/skills")
    if path == d .. "/skills" and mode == "120000" then
        assert_resolves(d .. "/skills")
    else
        -- Direction 2: a canonical skill this runtime cannot see.
        for _, s in ipairs(canonical) do
            local link = d .. "/skills/" .. s
            local m, _, p = index_entry(link)
            if m == "120000" and p == link then
                assert_resolves(link)
            elseif not is_declared(s) then
                refuse("violation:missing-from-runtime:" .. link,
                    "skills/" .. s .. " is canonical but " .. d .. "/skills does not link it, so an agent launched under that harness cannot see the skill",
                    "link it (ln -s ../../skills/" .. s .. " " .. link .. " && git add " .. link .. "), or link the whole tree as .gemini does (" .. d .. "/skills -> ../skills); skills/HARNESS-SCOPED.txt is only for a skill that exists for one runtime alone")
            end
        end
    end
end

verdict.emit("ok:skills-single-source:" .. runtime_count .. ":" .. #canonical, 0)
