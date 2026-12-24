#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2731-rt75, order:2734-azki, spec:ci-release
--
-- check-litmus-step-scripts-exist.lua — every repo script a litmus step's
-- `command:` names must exist in the tree. 727e468b0 (1437-5czv) ported
-- scripts/test-headless-env-lock-is-single.sh to Lua and deleted it, and
-- litmus:unreferenced-slow-and-regime-fixtures-run step 3 kept running the .sh:
-- rc 127 on every platform, found only when a darwin triage ran the file
-- (2731-rt75). A deleted script is a fact about the tree, so it is refused at
-- the door instead of at the slow run that happens to reach the step.
--
-- A path is a `scripts/...` or `images/...` token ending .sh/.lua/.py/.mjs/.js
-- on a `command:` line (or a continuation of one). Tokens holding `$`, `*` or
-- `<` are templates and are not checked. Comment lines are never scanned.
--
-- MARKER (2734-azki). A step that names a missing path ON PURPOSE (a negative
-- control's bogus path, `test ! -e <retired.sh>` proving a port retired its
-- original, a grep literal) carries, inside the step and above its command:
--     # missing-path-ok: <path> <why>
-- It admits exactly that path within that step (an item runs from its `- `
-- line, or from a top-level key such as `rollback:`, to the next one). An empty
-- why admits nothing, and a marker whose path is not missing in its step is
-- refused as stale, so markers cannot outlive what they excuse.
--
-- POPULATION (2734-azki). The default target is the whole litmus directory.
-- When the target is a directory, fewer than MIN_FILES litmus files or
-- MIN_COMMANDS command lines is refused: a sweep that checked nothing passes
-- nothing. A single file (the fixture's scratch yamls) has no floor.
--
-- Usage: tillandsias-plan script run scripts/lua/check-litmus-step-scripts-exist.lua [-- <dir-or-file> [<root>]]
--   <root> is the tree the paths are resolved against (default: the cwd).
-- Verdict: ok:litmus-step-scripts-exist:<f> files <c> commands <n> paths <m> marked
--        | violation:litmus-step-scripts-exist:<n> | refused:litmus-step-scripts-exist:<why>

local NAME = "litmus-step-scripts-exist"
local TARGET = arg[1] or "openspec/litmus-tests"
local ROOT = arg[2] or "."
local MIN_FILES, MIN_COMMANDS = 650, 3000
if not fs.exists(TARGET) then
    verdict.emit("refused:" .. NAME .. ":no-target:" .. TARGET, 1,
        "  why: there is no litmus file or directory there, so nothing was read\n  remedy: pass the litmus directory or one litmus .yaml file")
end

local is_dir = not TARGET:match("%.ya?ml$")
local files
if is_dir then files = fs.walk(TARGET, { suffix = ".yaml" }) else files = { TARGET } end
table.sort(files)

local EXT = { sh = true, lua = true, py = true, mjs = true, js = true }
local hits, checked, commands, marked = {}, 0, 0, 0
for _, f in ipairs(files) do
    local n, in_cmd = 0, false
    local marks, used, mark_line = {}, {}, {}
    local function close_item()
        for p, ln in pairs(mark_line) do
            if not used[p] then
                hits[#hits + 1] = f .. ":" .. ln .. ": stale marker: missing-path-ok names " .. p .. ", which this step does not name as a missing path"
            end
        end
        marks, used, mark_line = {}, {}, {}
    end
    for l in (fs.read(f):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        n = n + 1
        if l:match("^%s*#") then
            local p, why = l:match("^%s*#%s*missing%-path%-ok:%s*(%S+)%s*(.*)$")
            if p and why:match("%S") then marks[p], mark_line[p] = true, n end
        else
            if l:match("^%s*%- ") or l:match("^[%w_]") then close_item() end
            local key = l:match("^[ %-]*([%w_]+):")
            if key then
                in_cmd = (key == "command")
                if in_cmd then commands = commands + 1 end
            end
            if in_cmd then
                for tok in l:gmatch("[%w_./%-]+") do
                    local p = tok:match("^%.?/?(scripts/[%w_./%-]+)$") or tok:match("^%.?/?(images/[%w_./%-]+)$")
                    local ext = p and p:match("%.(%w+)$")
                    if p and ext and EXT[ext] then
                        checked = checked + 1
                        if not fs.exists(ROOT .. "/" .. p) then
                            if marks[p] then
                                if not used[p] then marked = marked + 1 end
                                used[p] = true
                            else
                                hits[#hits + 1] = f .. ":" .. n .. ": " .. p .. " does not exist"
                            end
                        end
                    end
                end
            end
        end
    end
    close_item()
end

out.line("population: " .. #files .. " files, " .. commands .. " commands, " .. checked .. " paths, " .. marked .. " marked")
if is_dir and (#files < MIN_FILES or commands < MIN_COMMANDS) then
    verdict.emit("refused:" .. NAME .. ":population:" .. #files .. " files " .. commands .. " commands", 1,
        "  why: a directory sweep below the floor (" .. MIN_FILES .. " files, " .. MIN_COMMANDS .. " commands) has read too little to vouch for the corpus\n  remedy: point it at openspec/litmus-tests, or lower MIN_FILES/MIN_COMMANDS in the same change that retires litmus files")
end
if #hits == 0 then
    verdict.emit("ok:" .. NAME .. ":" .. #files .. " files " .. commands .. " commands " .. checked .. " paths " .. marked .. " marked", 0)
end
for _, h in ipairs(hits) do out.line("  " .. h) end
verdict.emit("violation:" .. NAME .. ":" .. #hits, 1,
    "  why: a litmus step that runs a missing script fails rc 127 wherever it runs and proves nothing\n  remedy: point the step at the script's replacement (git log --diff-filter=D -- <path> names the commit that removed it), drop the step, or, if the path is missing on purpose, add `# missing-path-ok: <path> <why>` inside the step above its command")
