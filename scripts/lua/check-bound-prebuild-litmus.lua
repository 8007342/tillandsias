-- @trace order:2723-zfsa, order:748-tkjx, spec:ci-release
--
-- check-bound-prebuild-litmus.lua — run the pre-build litmus tests bound to the
-- files a candidate changes, and refuse on a red.
--
-- WHY: ./build.sh --check runs no litmus (748-tkjx), so a change that broke a
-- pre-build litmus landed green and the red surfaced only at the release cut.
-- The v56.12.9.1 cut found 16 at once (2026-12-09); one was #2161 removing the
-- plan-lane path-set fallback while litmus:plan-only-push-lane-shape's scaffold
-- copied the hook without the file. scripts/litmus-covering-specs.sh (748-tkjx's
-- reverse map) names that test for #2161's paths; only the running was missing.
--
-- Selection: every test litmus-covering-specs.sh maps a changed path to, at
-- either match tier, whose binding is `bound` and whose `phase:` is pre-build.
-- Each runs alone: run-litmus-test.sh <spec> --test <test> --phase pre-build.
--
-- Usage: tillandsias-plan script run scripts/lua/check-bound-prebuild-litmus.lua -- <base> [<head>]
--   <head> defaults to HEAD. The changed set is `git diff --name-only <base> <head>`.
--   TILLANDSIAS_BOUND_LITMUS_LIST=1 lists the selection and runs nothing.
-- Verdicts (stdout, last line):
--   ok:bound-prebuild-litmus:<n> ran           (0 when nothing changed is covered)
--   violation:bound-prebuild-litmus:<n>-red:<test>[,<test>...]
--   could-not-run:bound-prebuild-litmus:<why>
-- @env TILLANDSIAS_BOUND_LITMUS_LIST

local base, head = (arg or {})[1], (arg or {})[2] or "HEAD"
if not base or base == "" then
    verdict.could_not_run("bound-prebuild-litmus", "no base ref given")
end

local d = proc.run({ argv = { "git", "diff", "--name-only", base, head }, timeout_ms = 60000 })
if not d.ok then
    verdict.could_not_run("bound-prebuild-litmus", "git diff " .. base .. " " .. head .. " failed: " .. text.trim(d.stderr or ""))
end
local files = {}
for _, f in ipairs(text.lines(d.stdout or "")) do
    if f ~= "" and fs.exists(f) then files[#files + 1] = f end
end
if #files == 0 then verdict.ok("bound-prebuild-litmus", "0 ran") end

-- native-argv: the land queue runs this on its Linux host only (2723-zfsa)
local cargv = { "bash", "scripts/litmus-covering-specs.sh" }
for _, f in ipairs(files) do cargv[#cargv + 1] = f end
local c = proc.run({ argv = cargv, timeout_ms = 120000 })
local cov = c.stdout or ""
if not cov:find("ok:litmus%-coverage:") and not cov:find("\tspec:") then
    verdict.could_not_run("bound-prebuild-litmus", "litmus-covering-specs.sh gave no coverage verdict: " .. text.trim(c.stderr or ""))
end

local function phase_of(test)
    local p = "openspec/litmus-tests/litmus-" .. test:gsub("^litmus:", "") .. ".yaml"
    if not fs.exists(p) then return nil end
    return fs.read(p):match("\nphase:%s*([%w%-]+)") or fs.read(p):match("^phase:%s*([%w%-]+)")
end

local picked, seen = {}, {}
for _, l in ipairs(text.lines(cov)) do
    local spec, test, bind = l:match("^[^\t]*\tspec:([^\t]+)\ttest:([^\t]+)\t[^\t]*\tbinding:(%S+)")
    if spec and bind == "bound" and not seen[test] and phase_of(test) == "pre-build" then
        seen[test] = true
        picked[#picked + 1] = { spec = spec, test = test }
    end
end
table.sort(picked, function(a, b) return a.test < b.test end)

if env.get("TILLANDSIAS_BOUND_LITMUS_LIST") == "1" then
    for _, p in ipairs(picked) do out.line(p.spec .. "\t" .. p.test) end
    verdict.ok("bound-prebuild-litmus", #picked .. " selected (list only)")
end

local red = {}
for _, p in ipairs(picked) do
    -- native-argv: the land queue runs this on its Linux host only (2723-zfsa)
    local r = proc.run({ argv = { "bash", "scripts/run-litmus-test.sh", p.spec, "--test", p.test, "--phase", "pre-build", "--compact" },
        timeout_ms = 600000 })
    if r.ok then
        out.line("ok:   " .. p.test)
    else
        out.line("RED:  " .. p.test .. " (spec " .. p.spec .. ", rc " .. tostring(r.code) .. ")")
        for _, ln in ipairs(text.lines(r.stdout or "")) do
            if ln:find("FAIL", 1, true) or ln:find("expected=", 1, true) or ln:find("output=", 1, true) then
                out.line("      " .. ln)
            end
        end
        red[#red + 1] = p.test
    end
end

if #red > 0 then
    verdict.emit("violation:bound-prebuild-litmus:" .. #red .. "-red:" .. table.concat(red, ","), 1)
end
verdict.ok("bound-prebuild-litmus", #picked .. " ran")
