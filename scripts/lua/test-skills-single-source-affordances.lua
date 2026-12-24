#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1247-amcu, order:631-wpkd, spec:methodology-accountability
--
-- test-skills-single-source-affordances.lua — every refusal of
-- scripts/lua/check-skills-single-source.lua says WHY it refused and WHAT would
-- make it not a refusal (1247-amcu): labelled "  why:" / "  remedy:" lines on
-- stderr, beside its unchanged one-line stdout verdict.
--
-- A scratch git repo with one canonical skill and one runtime is bent three
-- ways and each refusal is RUN; the rest are pinned STATICALLY:
--   1 second-source  a real directory where a link belongs
--   2 absolute-link  a runtime link with an absolute target
--   3 dangling-link  a runtime link to an untracked path
--   4 STATIC every "violation:" literal in the checker is the first argument
--     of a refuse(verdict, why, remedy) call, and refuse() writes both labelled
--     lines before it emits (2590-bauf: the checker was .sh,
--     whose sites were matched by `echo "violation:` and an _afford beside it).
--
-- Usage: tillandsias-plan script run scripts/lua/test-skills-single-source-affordances.lua
-- Verdict: ok:skills-single-source-affordances:<n> arms | violation:skills-single-source-affordances:<arm>

local SUBJECT = "scripts/lua/check-skills-single-source.lua"
local PLAN = (require "common.fixture").plan_binary()
local arms, failed = 0, {}

local function arm(name, cond, detail)
    if cond then
        arms = arms + 1
        out.line("ok:   " .. name)
    else
        failed[#failed + 1] = name
        out.line("FAIL: " .. name .. " — " .. tostring(detail))
    end
end

local function afforded(err)
    return err:find("  why: %S") ~= nil and err:find("  remedy: %S") ~= nil
end

local root = require("common.fixture").repo_root()
local REL = "target/plan-scratch/sss-afford-" .. tostring(time.now_ms())

-- repo(name, setup): a fresh git repo with skills/alpha and a .rt runtime,
-- bent by `setup(dir)`, committed to the index.
local function repo(name, setup)
    local rel = REL .. "/" .. name
    local dir = root .. "/" .. rel
    fs.mkdir(rel .. "/skills/alpha")
    fs.write(rel .. "/skills/alpha/SKILL.md", "# alpha\n")
    fs.mkdir(rel .. "/.rt/skills")
    proc.run{ argv = { "git", "-C", dir, "init", "-q" } }
    setup(dir, rel)
    proc.run{ argv = { "git", "-C", dir, "add", "-A" } }
    return dir
end
-- link(dir, target): .rt/skills/alpha as a link, written to the index, which is what the checker reads.
-- Git Bash's ln -s leaves a copy on Windows, so the worktree cannot hold it on every host.
local function link(dir, target)
    local h = proc.run{ argv = { "git", "-C", dir, "hash-object", "-w", "--stdin" }, stdin = target }
    proc.run{ argv = { "git", "-C", dir, "update-index", "--add", "--cacheinfo", "120000," .. text.trim(h.stdout or "") .. ",.rt/skills/alpha" } }
    return dir
end

local function check(dir)
    local r = proc.run{ argv = { PLAN, "script", "run", root .. "/" .. SUBJECT }, timeout_ms = 30000,
        env = { SKILLS_CHECK_ROOT = dir, SKILLS_CHECK_RUNTIMES = ".rt" } }
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end

local rc, so, se = check(repo("second", function(_, rel)
    fs.mkdir(rel .. "/.rt/skills/alpha")
    fs.write(rel .. "/.rt/skills/alpha/SKILL.md", "# a copy\n")
end))
arm("1 second-source refuses with why and remedy",
    rc == 1 and so == "violation:second-source:.rt/skills/alpha" and afforded(se), "rc=" .. tostring(rc) .. " " .. so .. " | " .. se)

local none = function() end
rc, so, se = check(link(repo("absolute", none), "/srv/skills/alpha"))
arm("2 absolute-link refuses with why and remedy",
    rc == 1 and so:find("violation:absolute-link-target:.rt/skills/alpha", 1, true) == 1 and afforded(se), "rc=" .. tostring(rc) .. " " .. so .. " | " .. se)

rc, so, se = check(link(repo("dangling", none), "../../skills/no-such-skill"))
arm("3 dangling-link refuses with why and remedy",
    rc == 1 and so:find("violation:dangling-link:.rt/skills/alpha", 1, true) == 1 and afforded(se), "rc=" .. tostring(rc) .. " " .. so .. " | " .. se)

-- 4 static
local src = fs.read(SUBJECT) or ""
local bare, n, sites, body, in_refuse = {}, 0, 0, "", false
for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if line:match("^local function refuse%(") then in_refuse = true end
    if in_refuse then
        body = body .. line .. "\n"
        if line:match("^end") then in_refuse = false end
    end
    local emits = (line:find('"violation:', 1, true) or line:find('"refused:', 1, true))
        and not line:match("^%s*%-%-")
    if emits then
        sites = sites + 1
        if not line:match("^%s*refuse%(") then bare[#bare + 1] = tostring(n) end
    end
end
local wi, ri, ei = body:find('"  why: "', 1, true), body:find('"  remedy: "', 1, true), body:find("verdict.emit(v, 1)", 1, true)
arm("4 every verdict site is a refuse(verdict, why, remedy) call, and refuse prints why and remedy before emitting",
    sites > 0 and #bare == 0 and wi and ri and ei and wi < ei and ri < ei,
    "sites=" .. sites .. " bare verdict lines: " .. table.concat(bare, ",") .. " refuse-body-ok=" .. tostring(wi and ri and ei and true))

proc.run{ argv = { "rm", "-rf", root .. "/" .. REL } }
if #failed > 0 then
    verdict.emit("violation:skills-single-source-affordances:" .. failed[1]:gsub("%s+", "-"), 1)
end
verdict.emit("ok:skills-single-source-affordances:" .. arms .. " arms", 0)
