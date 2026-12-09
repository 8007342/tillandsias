-- @trace order:2731-rt75, spec:ci-release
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
-- `<` are templates and are not checked.
--
-- Default target is the file 2731-rt75 was found in; pass a directory to sweep
-- more (the whole corpus still names ~30 retired .sh files, mostly in retired
-- or negative-control steps, and is not gated yet).
--
-- Usage: tillandsias-plan script run scripts/lua/check-litmus-step-scripts-exist.lua [-- <dir-or-file> [<root>]]
--   <root> is the tree the paths are resolved against (default: the cwd).
-- Verdict: ok:litmus-step-scripts-exist:<n> paths | violation:litmus-step-scripts-exist:<n>

local NAME = "litmus-step-scripts-exist"
local TARGET = arg[1] or "openspec/litmus-tests/litmus-unreferenced-slow-and-regime-fixtures-run.yaml"
local ROOT = arg[2] or "."
if not fs.exists(TARGET) then
    verdict.emit("refused:" .. NAME .. ":no-target:" .. TARGET, 1,
        "  why: there is no litmus file or directory there, so nothing was read\n  remedy: pass the litmus directory or one litmus .yaml file")
end

local files
if TARGET:match("%.ya?ml$") then files = { TARGET } else files = fs.walk(TARGET, { suffix = ".yaml" }) end
table.sort(files)

local EXT = { sh = true, lua = true, py = true, mjs = true, js = true }
local hits, checked = {}, 0
for _, f in ipairs(files) do
    local n, in_cmd = 0, false
    for l in (fs.read(f):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        n = n + 1
        local key = l:match("^[ %-]*([%w_]+):")
        if key then in_cmd = (key == "command") end
        if in_cmd then
            for tok in l:gmatch("[%w_./%-]+") do
                local p = tok:match("^%.?/?(scripts/[%w_./%-]+)$") or tok:match("^%.?/?(images/[%w_./%-]+)$")
                local ext = p and p:match("%.(%w+)$")
                if p and ext and EXT[ext] then
                    checked = checked + 1
                    if not fs.exists(ROOT .. "/" .. p) then
                        hits[#hits + 1] = f .. ":" .. n .. ": " .. p .. " does not exist"
                    end
                end
            end
        end
    end
end

if #hits == 0 then verdict.emit("ok:" .. NAME .. ":" .. checked .. " paths", 0) end
for _, h in ipairs(hits) do out.line("  " .. h) end
verdict.emit("violation:" .. NAME .. ":" .. #hits, 1,
    "  why: a litmus step that runs a missing script fails rc 127 wherever it runs and proves nothing\n  remedy: point the step at the script's replacement (git log --diff-filter=D -- <path> names the commit that removed it), or drop the step")
