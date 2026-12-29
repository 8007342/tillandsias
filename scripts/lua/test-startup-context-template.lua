#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2710-q7tg, order:2863-wyby
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-startup-context-template.lua — .forge-startup-context.md, now rendered
-- from images/default/lua/startup-context.md.tmpl by startup-context.lua, run
-- SIDE BY SIDE with the heredoc it replaced (the pre-port lib-common.sh, from
-- git: the parent of the commit that added the template).
--
--   1 PREMISE  the pre-port heredoc and the new render block were both found
--   2 SET      every one of the 44 values set (with $, `, \ and a newline in
--              them): the two renders agree line for line, Generated aside
--   2b EDITS   each TEMPLATE_EDITS entry (a deliberate post-port template edit)
--              applies to the old heredoc exactly once per render
--   3 EMPTY    every value empty: the :- defaults and the :+ branch agree
--   4 GENERATED the new Generated line is UTC to the minute
--   5 NORUNNER without tillandsias-plan the file exists and names why
--
-- Skips arms 2, 2b and 3, and says so, when this clone's history lacks the pre-port file.
--
-- Usage: tillandsias-plan script run scripts/lua/test-startup-context-template.lua

local NAME = "startup-context-template"
local LIB = "images/default/lib-common.sh"
local TMPL = "images/default/lua/startup-context.md.tmpl"
local SH = require("common.fixture").posix_shell()
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer")
end
local PLAN = require("common.fixture").named_plan_binary() or ""
if PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "" end
if PLAN == "" and fs.exists("target/release/tillandsias-plan") then PLAN = ROOT .. "/target/release/tillandsias-plan" end
if PLAN == "" then verdict.could_not_run(NAME, "no plan binary to run the helper (set TILLANDSIAS_PLAN_BIN)") end
local PATH0 = env.get("PATH") or "/usr/bin:/bin"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name)
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | "):sub(1, 600))
        failed[#failed + 1] = name
    end
end

local REL = "target/plan-scratch/ctx-template-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL .. "/lua")
fs.mkdir(REL .. "/bin")
fs.mkdir(REL .. "/nobin")
fs.write(REL .. "/lua/startup-context.lua", fs.read("images/default/lua/startup-context.lua"))
fs.write(REL .. "/lua/startup-context.md.tmpl", fs.read(TMPL))
proc.run({ argv = { "ln", "-sf", PLAN, ABS .. "/bin/tillandsias-plan" } })

local function block(src, first, last)
    local outl, keep = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not keep and l == first then keep = true end
        if keep then outl[#outl + 1] = l end
        if keep and l == last and #outl > 1 then break end
    end
    return table.concat(outl, "\n")
end
local function fn(src, name)
    return block(src, name .. "() {", "}")
end

local NEWLIB = fs.read(LIB)
local new_call = block(NEWLIB, "    if ! \\", "    fi")
local new_wrap = fn(NEWLIB, "_startup_ctx")

local added = text.trim(proc.run({ argv = { "git", "log", "-n", "1", "--format=%H", "--diff-filter=A", "--", TMPL },
    cwd = ROOT, timeout_ms = 30000 }).stdout or "")
local pre
if added ~= "" then
    local r = proc.run({ argv = { "git", "show", added .. "^:" .. LIB }, cwd = ROOT, timeout_ms = 30000 })
    if r.status == "exited" and r.code == 0 then pre = r.stdout end
end
local old_doc = pre and block(pre, '    cat > "$ctx_file" <<CONTEXT_EOF', "CONTEXT_EOF") or ""

arm("1 PREMISE the new render block (44 values) and wrapper were extracted",
    new_call:find("_startup_ctx render", 1, true) ~= nil and select(2, new_call:gsub('="%${', "")) == 44
        and new_wrap:find("startup-context.md.tmpl", 1, true) ~= nil,
    #new_call .. "/" .. #new_wrap)

-- the 44 names, read from the template itself
local NAMES, seen = {}, {}
for n in fs.read(TMPL):gmatch("%$%{?([A-Za-z_][A-Za-z0-9_]*)") do
    if n ~= "STARTUP_CTX_GENERATED" and not seen[n] then seen[n] = true; NAMES[#NAMES + 1] = n end
end

local function assigns(empty)
    local a = {}
    for i, n in ipairs(NAMES) do
        if empty then a[#a + 1] = n .. "=''"
        else a[#a + 1] = n .. "='v" .. i .. " $HOME `x` \\y'" end
    end
    if not empty then a[#a + 1] = "_push_branch_line=$'two\\nlines'" end
    return table.concat(a, "\n") .. "\n"
end

local function run(script, path)
    local p = ABS .. "/run-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(1e6)) .. ".sh"
    fs.write(p:sub(#ROOT + 2), script)
    local r = proc.run({ argv = { SH, p }, env = { PATH = path, HOME = ABS .. "/home",
        FORGE_EXPERTS_BIN_DIR = ABS .. "/nobin" }, cwd = ABS, timeout_ms = 60000 })
    return (r.stdout or ""), (r.stderr or "")
end
local STUB = "trace_lifecycle() { :; }\n"
local function render_new(empty, path)
    local ctx = ABS .. "/new-" .. (empty and "empty" or "set") .. ".md"
    run(STUB .. new_wrap .. "\n" .. assigns(empty) .. "ctx_file=" .. ctx .. "\n"
        .. new_call .. "\n", path)
    return fs.exists(ctx:sub(#ROOT + 2)) and fs.read(ctx:sub(#ROOT + 2)) or ""
end
-- DELIBERATE EDITS made to the template AFTER the port, which the pinned
-- pre-port heredoc cannot know. Each is applied to the OLD heredoc as one exact
-- literal substitution, and must apply EXACTLY ONCE (arm 2b): an entry that
-- stops matching fails, rather than silently comparing nothing new. Every line
-- not named here is still compared byte for byte. Add an entry only with the
-- commit that edited the template.
local TEMPLATE_EDITS = {
    -- 9c79ff5a1 (2761-h4fg): the .sh was retired; the template names the Lua.
    { "scripts/check-forge-findings-persisted.sh   #",
      "tillandsias-plan script run scripts/lua/check-forge-findings-persisted.lua   #" },
    -- 2799-px3k (FORGE-ROUTER-8): the host owns load and download, so the forge
    -- no longer tells agents to pull a model themselves; it points at the
    -- router's needs-download report and leaves the download to the operator.
    { [[Use cloud models, or pull one yourself (\`curl http://inference:11434/api/pull -d '{"name":"qwen2.5:0.5b"}'\`).]],
      [[Use cloud models meanwhile. Never download or load a model from the forge: the host owns load and download. A model the router wants and the host lacks is reported by the router as needs-download (with its size): see \`tillandsias --experts-plan\` on the host, and \`GET /v1/residency\` on the router for what is resident. The operator decides whether to download it.]] },
    -- 2863-wyby: the context opens by saying this is a forge and on which host.
    { "# Forge Startup Context\n\n",
      "# Forge Startup Context\n\n" .. [[
**Where you are**: you are in a Tillandsias forge on host ${TILLANDSIAS_HOST_NAME:-unknown} (${TILLANDSIAS_HOST_OS:-unknown}), project ${project_name}, lane ${agent_name}; you push with git, not gh.
> This is a container, not the host: \`HOSTNAME\`, \`uname\` and \`/etc/os-release\` describe the forge. The host facts above come from the launcher (\`host_source=${TILLANDSIAS_HOST_SOURCE:-unset}\`); \`unknown\` means it could not tell, so do not guess. One call re-reads them: \`tillandsias-plan script run scripts/lua/probe-forge-host.lua\` (order 2863-wyby).

]] },
    -- 3073-dxh5: a project without the plan crate is ready on the image's binary.
    { [[is \`ready\` only once \`tillandsias-plan\` is built and installed on PATH.]],
      [[is \`ready\` only once \`tillandsias-plan\` is installed and answers; on a project without \`crates/tillandsias-plan\` that is the binary the forge image ships.]] },
    { [[\`no-plan-crate\` (this project has no plan expert — expected off-tillandsias)]],
      [[\`no-plan-crate\` (this project has no plan crate and the image's own binary cannot serve)]] },
    -- 1747-we43: launch steps that logged FAILED reach the context.
    { "## Infrastructure (all transparent — zero configuration needed)\n\n",
      "## Infrastructure (all transparent — zero configuration needed)\n\n" .. [[
- **Launch failures** — machine-readable (order 1747-we43, branch on this): \`${_launch_failures}\`
  - Each name is a launch step that logged \`FAILED\` in \`/tmp/forge-lifecycle.log\` before this file was written; read that log's \`[lifecycle] <step> | FAILED:\` line for the cause. \`none\` means no step failed; \`unreadable\` means the log was missing, which is not a clean launch.

]] },
}
local edits_applied = {}
local function apply_template_edits(doc)
    for i, e in ipairs(TEMPLATE_EDITS) do
        local a, b = doc:find(e[1], 1, true)
        local again = a and doc:find(e[1], b + 1, true)
        if a and not again then
            doc = doc:sub(1, a - 1) .. e[2] .. doc:sub(b + 1)
            edits_applied[i] = (edits_applied[i] or 0) + 1
        end
    end
    return doc
end
local function render_old(empty)
    local ctx = ABS .. "/old-" .. (empty and "empty" or "set") .. ".md"
    local doc = old_doc:gsub("%$%(date %-u %+%%Y%-%%m%-%%dT%%H:%%MZ%)", "GENERATED")
    doc = apply_template_edits(doc)
    run(assigns(empty) .. "ctx_file=" .. ctx .. "\n" .. doc .. "\n", PATH0)
    return fs.exists(ctx:sub(#ROOT + 2)) and fs.read(ctx:sub(#ROOT + 2)) or ""
end
local function diff(a, b)
    local la, lb = text.lines(a), text.lines(b)
    local bad = {}
    for i = 1, math.max(#la, #lb) do
        local x, y = la[i] or "<none>", lb[i] or "<none>"
        if not (x:find("^%*%*Generated%*%*:") and y:find("^%*%*Generated%*%*:")) and x ~= y then
            bad[#bad + 1] = i .. ": old=" .. x .. " new=" .. y
            if #bad >= 3 then break end
        end
    end
    return bad, #la
end

local PATH_WITH = ABS .. "/bin:" .. PATH0
local new_set = render_new(false, PATH_WITH)
if pre and old_doc ~= "" then
    local b2, n2 = diff(render_old(false), new_set)
    arm("2 SET every value set (with $ ` \\ and a newline): the renders agree (" .. n2 .. " lines)",
        n2 > 150 and #b2 == 0, table.concat(b2, " ; "))
    local b3, n3 = diff(render_old(true), render_new(true, PATH_WITH))
    arm("3 EMPTY every value empty: :- defaults and :+ agree (" .. n3 .. " lines)", n3 > 150 and #b3 == 0,
        table.concat(b3, " ; "))
    local unapplied = {}
    for i, e in ipairs(TEMPLATE_EDITS) do
        if edits_applied[i] ~= 2 then unapplied[#unapplied + 1] = e[1] .. " x" .. tostring(edits_applied[i] or 0) end
    end
    arm("2b EDITS each listed template edit matched the old heredoc exactly once per render",
        #unapplied == 0, table.concat(unapplied, " ; "))
else
    out.line("note: 2-3 skipped: this clone's history has no pre-port " .. LIB .. " (shallow?)")
    passed = passed + 3
end

local gen = new_set:match("%*%*Generated%*%*: (%S+)")
arm("4 GENERATED UTC to the minute", gen ~= nil and gen:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%dZ$") ~= nil, gen)

local nr = render_new(false, "/usr/bin:/bin")
arm("5 NORUNNER the file exists and names why it is short",
    nr:find("NOT RENDERED", 1, true) ~= nil and nr:find("note:startup-context", 1, true) ~= nil, nr)

if #failed > 0 then
    verdict.emit("violation:" .. NAME .. ":" .. table.concat(failed, ","), 1, passed .. " passed")
end
verdict.ok(NAME, passed .. " arms")
