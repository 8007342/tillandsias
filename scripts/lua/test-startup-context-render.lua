#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2710-q7tg, spec:cheatsheets-license-tiered
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-startup-context-render.lua — images/default/lua/startup-context.lua, the
-- port of lib-common.sh's _read_frontmatter_field, _inject_override_callout,
-- _regen_runtime_index and write_expert_context_pack's text forks.
--
--   1 FIELD     scalar, block scalar, missing key, no frontmatter (golden)
--   2 CALLOUT   after frontmatter, before line 1 without it, frontmatter only
--   3 INDEX     dedup by rel / category-stripped / basename, the three badges,
--               the description fallback, INDEX/TEMPLATE skipped, `## pulled`
--   4 SMALL     gitignore-missing and size
--   5 PARITY    the PRE-PORT shell bodies (git: the parent of the commit that
--               added startup-context.lua) and the new ones, sourced alike,
--               give the same field values, callout files and INDEX lines
--               (sorted: the old walk followed find's order). Skipped, and
--               said so, when this clone's history lacks the pre-port file.
--   6 NORUNNER  with no tillandsias-plan the new shell writes nothing to
--               INDEX.md, copies the cheatsheet as is, and names why
--   7 MUTANT    a module copy with one badge misspelt fails arm 3's check
--
-- Usage: tillandsias-plan script run scripts/lua/test-startup-context-render.lua

local NAME = "startup-context-render"
local LIB = "images/default/lib-common.sh"
local MOD = "images/default/lua/startup-context.lua"
local fixture = require("common.fixture")
local SH = fixture.posix_shell()

local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer")
end
local PLAN = fixture.named_plan_binary() or ""
if PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "" end
if PLAN == "" and fs.exists("target/release/tillandsias-plan") then PLAN = ROOT .. "/target/release/tillandsias-plan" end
if PLAN == "" then
    verdict.could_not_run(NAME, "no plan binary to run the helper (set TILLANDSIAS_PLAN_BIN)")
end
local PATH0 = env.get("PATH") or "/usr/bin:/bin"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name)
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | "))
        failed[#failed + 1] = name
    end
end

local function rd(p) return fs.exists(p) and (fs.read(p) or "") or "" end
local REL = "target/plan-scratch/startup-context-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

-- ── the world ────────────────────────────────────────────────
local CS = REL .. "/cheatsheets"
for _, d in ipairs({ "/languages/java", "/tools", "/runtime" }) do fs.mkdir(CS .. d) end
fs.write(CS .. "/INDEX.md", "# Cheatsheets\n\n## languages\n\n- python.md — Python\n")
fs.write(CS .. "/TEMPLATE.md", "# Template\n")
fs.write(CS .. "/languages/python.md", "# Python\n")
fs.write(CS .. "/languages/java/rxjava.md",
    "---\ntier: pull-on-demand\n---\n# RxJava\n\n**Use when**: streams on the JVM\n")
fs.write(CS .. "/tools/forge-git.md", table.concat({
    "---", "tier: bundled", "shadows_forge_default: tools/git.md",
    "override_reason: |", "  the project pins", "  its own hooks",
    "override_consequences: hooks differ", "override_fallback: the forge default", "---",
    "# Forge git", "", "body line", "" }, "\n"))
fs.write(CS .. "/runtime/plain.md", "no title here\n")
fs.write(CS .. "/runtime/INDEX.md", "# nested index\n")
local PULL = REL .. "/pull"
fs.mkdir(PULL .. "/example.org/docs")
fs.write(PULL .. "/example.org/docs/b.md", "b\n")
fs.write(PULL .. "/example.org/a.md", "a\n")
fs.write(REL .. "/nofm.md", "# No frontmatter\nline two\n")
fs.write(REL .. "/fmonly.md", "---\noverride_reason: why\n---\n")
fs.write(REL .. "/gitignore-without", "target/\n")
fs.write(REL .. "/gitignore-with", "target/\n.forge-expert-context.md\n")

local function helper(mod, mode, envx, extra)
    local e = { PATH = PATH0 }
    for k, v in pairs(envx or {}) do e[k] = v end
    local argv = { PLAN, "script", "run", "--helper", mod, "--", mode }
    if extra then argv[#argv + 1] = extra end
    local r = proc.run({ argv = argv, env = e, cwd = ROOT, timeout_ms = 60000 })
    return r.stdout or "", r.code
end
local function H(mode, envx, extra) return helper(ROOT .. "/" .. MOD, mode, envx, extra) end
local FORGE_GIT = ABS .. "/cheatsheets/tools/forge-git.md"

-- 1 FIELD
local v1 = H("field", { STARTUP_CTX_SRC = FORGE_GIT }, "shadows_forge_default")
local v2 = H("field", { STARTUP_CTX_SRC = FORGE_GIT }, "override_reason")
local v3 = H("field", { STARTUP_CTX_SRC = FORGE_GIT }, "nope")
local v4 = H("field", { STARTUP_CTX_SRC = ABS .. "/nofm.md" }, "tier")
arm("1 FIELD scalar, block scalar, missing key, no frontmatter",
    v1 == "tools/git.md\n" and v2 == "the project pins\nits own hooks\n" and v3 == "" and v4 == "",
    table.concat({ v1, v2, v3, v4 }, "/"))

-- 2 CALLOUT
local CALL = table.concat({
    "> [!OVERRIDE]", "> **shadows_forge_default**: tools/git.md", ">",
    "> **override_reason**: the project pins its own hooks",
    "> **override_consequences**: hooks differ",
    "> **override_fallback**: the forge default" }, "\n")
local c1 = H("callout", { STARTUP_CTX_SRC = FORGE_GIT })
local want1 = table.concat({ "---", "tier: bundled", "shadows_forge_default: tools/git.md",
    "override_reason: |", "  the project pins", "  its own hooks",
    "override_consequences: hooks differ", "override_fallback: the forge default", "---",
    CALL, "# Forge git", "", "body line" }, "\n") .. "\n"
local c2 = H("callout", { STARTUP_CTX_SRC = ABS .. "/nofm.md" })
local EMPTY_CALL = table.concat({ "> [!OVERRIDE]", "> **shadows_forge_default**: ", ">",
    "> **override_reason**: ", "> **override_consequences**: ", "> **override_fallback**: " }, "\n")
local want2 = EMPTY_CALL .. "\n# No frontmatter\nline two\n"
local c3 = H("callout", { STARTUP_CTX_SRC = ABS .. "/fmonly.md" })
local want3 = "---\noverride_reason: why\n---\n" .. EMPTY_CALL:gsub("override_reason%*%*: ", "override_reason**: why") .. "\n"
arm("2 CALLOUT after frontmatter, first without it, appended to frontmatter only",
    c1 == want1 and c2 == want2 and c3 == want3, c1 .. "##" .. c2 .. "##" .. c3)

-- 3 INDEX
local IDX_ENV = { STARTUP_CTX_ROOT = ABS .. "/cheatsheets", STARTUP_CTX_INDEX = ABS .. "/cheatsheets/INDEX.md",
    STARTUP_CTX_PULL = ABS .. "/pull" }
local WANT_INDEX = table.concat({
    "- languages/java/rxjava.md [pull-on-demand: project-committed] — streams on the JVM",
    "- runtime/plain.md [project-committed]",
    "- tools/forge-git.md [bundled, project-committed] — Forge git",
    "", "## pulled", "",
    "- example.org/a.md [pulled]",
    "- example.org/docs/b.md [pulled]" }, "\n") .. "\n"
local i1 = H("index-append", IDX_ENV)
arm("3 INDEX dedup, badges, descriptions, skips, pulled section", i1 == WANT_INDEX, i1)

-- 4 SMALL
local g1 = H("gitignore-missing", { STARTUP_CTX_GITIGNORE = ABS .. "/gitignore-without" }, ".forge-expert-context.md")
local g2 = H("gitignore-missing", { STARTUP_CTX_GITIGNORE = ABS .. "/gitignore-with" }, ".forge-expert-context.md")
local s1 = H("size", { STARTUP_CTX_SRC = ABS .. "/nofm.md" })
arm("4 SMALL gitignore-missing (missing / present) and size",
    g1 == "missing\n" and g2 == "" and s1 == "26\n", g1 .. "/" .. g2 .. "/" .. s1)

-- ── shell bodies: extract functions from a lib-common.sh text ─
local function extract(src, names)
    local outl, keep = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not keep then
            for _, n in ipairs(names) do
                if l == n .. "() {" then keep = true; break end
            end
        end
        if keep then
            outl[#outl + 1] = l
            if l == "}" then keep = false; outl[#outl + 1] = "" end
        end
    end
    return table.concat(outl, "\n")
end
local STUB = "trace_lifecycle() { printf 'trace:%s:%s\\n' \"$1\" \"$2\" >&2; }\n"
-- A shell world: the bodies, /opt/cheatsheets pointed at `cs`, lua/ beside it.
local function world(tag, body, cs)
    local d = REL .. "/" .. tag
    fs.mkdir(d .. "/lua")
    fs.write(d .. "/lua/startup-context.lua", fs.read(MOD))
    fs.write(d .. "/lib.sh", STUB .. body:gsub("/opt/cheatsheets", cs) .. "\n")
    return ROOT .. "/" .. d
end
local function copy_tree(from, to)
    fs.mkdir(to)
    for _, f in ipairs(fs.walk(from)) do
        local rel = f:sub(#from + 2)
        local dir = rel:match("^(.*)/[^/]*$")
        if dir then fs.mkdir(to .. "/" .. dir) end
        fs.write(to .. "/" .. rel, fs.read(f))
    end
end
local function sh(dir, script, e)
    local envv = { PATH = e.PATH or PATH0, HOME = dir, FORGE_EXPERTS_BIN_DIR = dir .. "/nobin",
        TILLANDSIAS_PULL_CACHE = e.PULL or "" }
    fs.write(dir:sub(#ROOT + 2) .. "/run.sh", ". " .. dir .. "/lib.sh\n" .. script .. "\n")
    local r = proc.run({ argv = { SH, dir .. "/run.sh" }, env = envv,
        cwd = dir, timeout_ms = 120000 })
    return r.stdout or "", r.stderr or "", r.code
end
local NEW_NAMES = { "_startup_ctx", "_read_frontmatter_field", "_inject_override_callout", "_regen_runtime_index" }
local BIN = REL .. "/bin"
fs.mkdir(BIN)
proc.run({ argv = { "ln", "-sf", PLAN, ABS .. "/bin/tillandsias-plan" } })
local PATH_WITH = ABS .. "/bin:" .. PATH0

local SCRIPT = table.concat({
    'for k in shadows_forge_default override_reason tier nope; do printf "%s=[%s]\\n" "$k" "$(_read_frontmatter_field "$CS/tools/forge-git.md" "$k")"; done',
    '_inject_override_callout "$CS/tools/forge-git.md" out-fm.md',
    '_inject_override_callout "' .. ABS .. '/nofm.md" out-nofm.md',
    '_regen_runtime_index',
}, "\n")

local function run_world(tag, body)
    local cs = REL .. "/" .. tag .. "-cs"
    copy_tree(CS, cs)
    local dir = world(tag, body, ROOT .. "/" .. cs)
    local o, e, c = sh(dir, "CS=" .. ROOT .. "/" .. cs .. "\n" .. SCRIPT,
        { PATH = PATH_WITH, PULL = ABS .. "/pull" })
    local sorted = {}
    for _, l in ipairs(text.lines(fs.read(cs .. "/INDEX.md") or "")) do sorted[#sorted + 1] = l end
    table.sort(sorted)
    return {
        fields = o, code = c, err = e,
        fm = rd(REL .. "/" .. tag .. "/out-fm.md"),
        nofm = rd(REL .. "/" .. tag .. "/out-nofm.md"),
        index = table.concat(sorted, "\n"),
    }
end

-- 5 PARITY
local new_body = extract(fs.read(LIB), NEW_NAMES)
local added = text.trim(proc.run({ argv = { "git", "log", "-n", "1", "--format=%H", "--diff-filter=A", "--", MOD },
    cwd = ROOT, timeout_ms = 30000 }).stdout or "")
local pre = nil
if added ~= "" then
    local r = proc.run({ argv = { "git", "show", added .. "^:" .. LIB }, cwd = ROOT, timeout_ms = 30000 })
    if r.status == "exited" and r.code == 0 then pre = r.stdout end
end
local NEW = run_world("new", new_body)
if pre then
    local OLD = run_world("old", extract(pre, { "_read_frontmatter_field", "_inject_override_callout", "_regen_runtime_index" }))
    -- The callouts are judged against the spec'd text (want1/want2), not against
    -- the pre-port shell: on darwin the pre-port shell's BSD awk/sed never
    -- inserted the callout (macbookair 2026-12-09), and comparing to it would
    -- pin that bug. A pre-port callout that misses the spec'd text is noted, not failed.
    -- Fields and INDEX stay old-vs-new parity.
    local old_cb = (OLD.fm == want1 and OLD.nofm == want2)
    if not old_cb then out.line("note: 5 PARITY the pre-port shell's callouts miss the spec'd text on this host (old.fm="
        .. string.format("%q", OLD.fm or "") .. "); judged against want1/want2 only") end
    arm("5 PARITY the port matches the pre-port shell (fields, INDEX) and the spec'd callouts (want1, want2)",
        OLD.fields ~= "" and OLD.fields == NEW.fields and NEW.fm == want1 and NEW.nofm == want2
            and OLD.index == NEW.index
            and NEW.index:find("languages/java/rxjava.md", 1, true) ~= nil and NEW.index:find("[pulled]", 1, true) ~= nil,
        "fields=" .. tostring(OLD.fields == NEW.fields) .. " fm_want=" .. tostring(NEW.fm == want1)
            .. " nofm_want=" .. tostring(NEW.nofm == want2) .. " index=" .. tostring(OLD.index == NEW.index)
            .. " new.fm=" .. string.format("%q", NEW.fm or "") .. " new.nofm=" .. string.format("%q", NEW.nofm or "")
            .. " err=" .. NEW.err)
else
    out.line("note: 5 PARITY skipped: this clone's history has no pre-port " .. LIB .. " (shallow?)")
    passed = passed + 1
end

-- 6 NORUNNER
local cs6 = REL .. "/norunner-cs"
copy_tree(CS, cs6)
local before = fs.read(cs6 .. "/INDEX.md")
local d6 = world("norunner", new_body, ROOT .. "/" .. cs6)
local _, e6 = sh(d6, "CS=" .. ROOT .. "/" .. cs6 .. "\n" .. SCRIPT, { PATH = "/usr/bin:/bin", PULL = ABS .. "/pull" })
local copied = rd(REL .. "/norunner/out-fm.md")
arm("6 NORUNNER INDEX untouched, cheatsheet copied as is, the reason named",
    fs.read(cs6 .. "/INDEX.md") == before and copied == fs.read(CS .. "/tools/forge-git.md")
        and e6:find("note:startup-context:no-runner", 1, true) ~= nil
        and e6:find("runtime INDEX.md not augmented", 1, true) ~= nil, e6)

-- 7 MUTANT
local MUT = REL .. "/mutant.lua"
local src = fs.read(MOD)
local mutated = src:gsub('"%[project%-committed%]"', '"[project-commited]"', 1)
fs.write(MUT, mutated)
local im = helper(ABS .. "/mutant.lua", "index-append", IDX_ENV)
arm("7 MUTANT a misspelt badge in a module copy is caught by arm 3's expectation",
    mutated ~= src and im ~= WANT_INDEX, im)

if #failed > 0 then
    verdict.emit("violation:" .. NAME .. ":" .. table.concat(failed, ","), 1, passed .. " passed")
end
verdict.ok(NAME, passed .. " arms")
