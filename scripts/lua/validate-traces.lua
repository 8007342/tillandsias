#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:spec-traceability, spec:methodology-accountability, gap:OBS-004, spec:spec-trace-coverage-threshold
--
-- validate-traces.lua — the trace validator. Ported from a .sh of the same name (2622-vtrc) that
-- 2894-nn6s retired; one verdict line ends stdout (coordinator ruling on #1948: the JSON stays, a
-- verdict follows it).
--
--   (no option)                 Phase 1: ghost traces, orphaned specs, format violations
--   --warn-only                 Phase 1, exit 0 whatever it finds
--   --enforce-presence          Phase 1 + Phase 2 (a @trace before every crate `pub fn`)
--   --enforce-presence --warn-only
--   --coverage-threshold [N]    Phase 3 only: JSON coverage report, threshold N (default 90)
--   --root DIR                  (anywhere; fixtures) the tree to scan instead of the checkout
--
-- Verdicts:
--   ok:trace-coverage:pct=N                      coverage >= threshold, exit 0
--   refused:trace-coverage:pct=N<T               coverage below threshold T, exit 1
--   refused:trace-coverage:invalid-threshold     threshold not an integer 0-100, exit 1
--   ok:validate-traces:errors=E,warnings=W       Phase 1/2 clean, or --warn-only, exit 0
--   violation:validate-traces:errors=E,warnings=W  Phase 1/2 found errors, exit 1
--
-- Lua files are read too (2907-tdwy), comment lines only.
--
-- Searches run /usr/bin/grep with the .sh's own include/exclude sets; everything the .sh did
-- with a pipe (grep | grep | sed | sort) is done here on the captured text, so no verdict rests
-- on a pipeline's exit status (the 1069-c9w6 SIGPIPE class cannot occur).

local args, ROOT = {}, "."
do
    local i = 1
    while arg[i] do
        if arg[i] == "--root" then
            ROOT = arg[i + 1] or ""
            if ROOT == "" then verdict.emit("refused:validate-traces:bad-root", 2) end
            i = i + 2
        else
            args[#args + 1] = arg[i]
            i = i + 1
        end
    end
end
-- Absolute, as the .sh's ROOT was: its messages name files by "$ROOT/...".
if ROOT == "." then ROOT = (proc.run({ argv = { "pwd" } }).stdout or "."):gsub("\n$", "") end
local A1, A2 = args[1] or "", args[2] or ""
local WARN_ONLY = A1 == "--warn-only" or A2 == "--warn-only"
local ENFORCE_PRESENCE = A1 == "--enforce-presence"
local COVERAGE_MODE = A1 == "--coverage-threshold"
local SPECS_DIR = ROOT .. "/openspec/specs"
local GREP = "/usr/bin/grep"

local errors, warnings = 0, 0
local function err(m) io.stderr:write("ERROR: " .. m .. "\n"); errors = errors + 1 end
local function warn(m) io.stderr:write("WARN:  " .. m .. "\n"); warnings = warnings + 1 end

local function run(argv)
    local r = proc.run({ argv = argv, timeout_ms = 600000 })
    if r.status == "timed_out" then verdict.emit("could-not-run:validate-traces:timeout:" .. argv[1], 3) end
    return r
end
local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end
local function find(argv) return lines(run(argv).stdout) end
local function basename(p) return (p:gsub("/+$", ""):match("([^/]+)$")) end

-- "$ROOT"/*.sh: an unmatched glob only produced a grep error the .sh discarded, so it is omitted.
local ROOT_SH = find({ "find", ROOT, "-mindepth", "1", "-maxdepth", "1", "-name", "*.sh", "-type", "f" })
table.sort(ROOT_SH)
local function with_roots(argv, dirs)
    for _, d in ipairs(dirs) do argv[#argv + 1] = ROOT .. "/" .. d end
    for _, f in ipairs(ROOT_SH) do argv[#argv + 1] = f end
    return argv
end
local function grep(opts, pattern, dirs)
    local argv = { GREP }
    for _, o in ipairs(opts) do argv[#argv + 1] = o end
    argv[#argv + 1] = "-e"
    argv[#argv + 1] = pattern
    return run(with_roots(argv, dirs))
end
local SPEC_ROOTS = { "scripts", "crates", "images", "methodology" }
local INC4 = { "--include=*.rs", "--include=*.sh", "--include=*.toml", "--include=*.yaml" }
local function is_dir(p)
    return run({ "test", "-d", p }).code == 0
end
local function spec_dirs()
    local t = {}
    for _, p in ipairs(find({ "find", SPECS_DIR, "-mindepth", "1", "-maxdepth", "1", "-type", "d" })) do
        t[#t + 1] = basename(p)
    end
    table.sort(t)
    return t
end
-- 2907-tdwy: the annotations in Lua. Only a COMMENT line counts: Lua fixtures quote
-- invented spec names in strings, and a quoted name neither covers a spec nor is a
-- ghost. The names are matched whole.
local LUA_LINES = lines(grep({ "-rn", "--include=*.lua", "--exclude-dir=.claude", "--exclude-dir=target",
    "--exclude-dir=target-musl" }, "^[[:space:]]*--.*@trace", { "scripts", "lib", "crates", "images", "methodology" }).stdout)
local IN_LUA = {}
for _, l in ipairs(LUA_LINES) do
    for s in l:gmatch("spec:([%w_%-]+)") do IN_LUA[s] = true end
end
local function has_trace(name)
    if IN_LUA[name] then return true end
    local opts = { "-rq" }
    for _, o in ipairs(INC4) do opts[#opts + 1] = o end
    return grep(opts, "spec:" .. name, SPEC_ROOTS).code == 0
end

-- ===================================================================== Phase 3
if COVERAGE_MODE then
    local t = (A2 ~= "") and A2 or "90"
    local n = t:match("^%d+$") and tonumber(t)
    if not n or n < 0 or n > 100 then
        err("Invalid threshold: " .. t .. " (must be 0-100)")
        verdict.emit("refused:trace-coverage:invalid-threshold", 1)
    end
    local names = spec_dirs()
    local total, with, uncovered = #names, 0, {}
    for _, name in ipairs(names) do
        if has_trace(name) then with = with + 1 else uncovered[#uncovered + 1] = name end
    end
    local pct = (total == 0) and 0 or (with * 100) // total
    local pass = pct >= n
    print("{")
    print('  "coverage_percentage": ' .. pct .. ",")
    print('  "specs_with_traces": ' .. with .. ",")
    print('  "total_active_specs": ' .. total .. ",")
    print('  "threshold": ' .. t .. ",")
    print('  "status": "' .. (pass and "PASS" or "FAIL") .. '",')
    print('  "uncovered_count": ' .. #uncovered)
    print("}")
    if not pass then
        print("")
        io.stderr:write("Uncovered specs (no @trace annotations in code):\n")
        for _, s in ipairs(uncovered) do io.stderr:write("  - " .. s .. "\n") end
        print("")
        -- The .sh named the LAST uncovered spec here (its loop variable); kept.
        io.stderr:write("Action: Add @trace spec:" .. (uncovered[#uncovered] or "") ..
            " annotations to code that implements these specs\n")
        verdict.emit("refused:trace-coverage:pct=" .. pct .. "<" .. t, 1)
    end
    verdict.emit("ok:trace-coverage:pct=" .. pct, 0)
end

-- ===================================================================== Phase 1
do
    local EXCL = { "--exclude-dir=.claude", "--exclude-dir=target" }
    -- Ghost traces.
    local r = grep({ "-rn", "--include=*.rs", "--include=*.sh", "--include=*.toml", "--include=*.nix",
        EXCL[1], EXCL[2], "--exclude-dir=target-musl" }, "@trace", SPEC_ROOTS)
    local seen, annotated = {}, {}
    for _, l in ipairs(lines(r.stdout)) do
        for s in l:gmatch("spec:([%w_%-]+)") do
            if not seen[s] then seen[s] = true; annotated[#annotated + 1] = s end
        end
    end
    for s in pairs(IN_LUA) do
        if not seen[s] then seen[s] = true; annotated[#annotated + 1] = s end
    end
    table.sort(annotated)
    local in_flight = {}
    for _, p in ipairs(find({ "find", ROOT .. "/openspec/changes", "-maxdepth", "4", "-name", "spec.md",
            "!", "-path", "*/archive/*" })) do
        in_flight[basename(p:gsub("/[^/]*$", ""))] = true
    end
    for _, s in ipairs(annotated) do
        if not is_dir(SPECS_DIR .. "/" .. s) then
            if in_flight[s] then
                warn("ghost trace 'spec:" .. s .. "' — in-flight change covers it")
            else
                err("ghost trace 'spec:" .. s .. "' — no spec file")
            end
        end
    end
    -- Orphaned specs.
    for _, s in ipairs(spec_dirs()) do
        if not has_trace(s) then warn("orphaned spec '" .. s .. "' — no annotations") end
    end
    -- Format violations.
    r = grep({ "-rn", "--include=*.rs", "--include=*.sh", EXCL[1], EXCL[2] }, "@trace", { "scripts", "crates" })
    local noted = lines(r.stdout)
    for _, l in ipairs(LUA_LINES) do noted[#noted + 1] = l end
    for _, l in ipairs(noted) do
        local file, lineno, c = l:match("^(%a?:?[^:]*):(%d+):(.*)$") -- C:/x:12:text too (2974-q53a)
        if file and c:find("spec:", 1, true) then
            local comment = c:match("^%s*//") or c:match("^%s*#") or c:match("^%s*%-%-")
            if not (comment and not c:find("@trace%s+spec:[%w_%-]")) then
                local at = file .. ":" .. lineno
                if c:find("@trace.*spec:[%w_%-]+, *$") then warn("trailing comma: " .. at) end
                if c:find("@trace.*spec:[%w_%-]+.*—") then warn("em-dash note: " .. at) end
                if c:find("@trace.*spec:[%w_%-]+ *%(") then warn("paren note: " .. at) end
                if c:find("@trace.*spec:[%w_%-]+.*https://") then warn("inline URL: " .. at) end
                if c:find("[%w\"].*// @trace spec:") then warn("inline-after-code: " .. at) end
            end
        end
    end
    -- TRACES.md contamination.
    if run({ GREP, "-q", "-e", "\\.claude/worktrees/", ROOT .. "/TRACES.md" }).code == 0 then
        warn("TRACES.md contains worktree paths — regenerate")
    end
end

-- ===================================================================== Phase 2
-- @trace spec:enforce-trace-presence
if ENFORCE_PRESENCE then
    local files = find({ "find", ROOT .. "/crates", "-name", "*.rs", "-type", "f",
        "!", "-path", "*target*", "!", "-path", "*.claude*" })
    local found = {}
    for _, file in ipairs(files) do
        local ok, body = pcall(fs.read, file)
        if ok and body then
            local L = {}
            for l in (body:gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do L[#L + 1] = l end
            local module_trace = body:find("#!%[[^\n]*@trace[^\n]*spec:") ~= nil
            for i, c in ipairs(L) do
                local decl = c:match("^%s*pub%s+async%s+(%a+)%s") or c:match("^%s*pub%s+(%a+)%s")
                if decl == "fn" or decl == "trait" or decl == "struct" or decl == "enum" then
                    -- The .sh named only fns: its trait|struct|enum branch was written `\(trait\|...\)`,
                    -- which bash's =~ reads as literal parentheses and bars, so it never matched and
                    -- those declarations were skipped. Kept, so the port reports what the .sh reported.
                    local name = c:match("pub%s+async%s+fn%s+([%a_][%w_]*)") or c:match("pub%s+fn%s+([%a_][%w_]*)")
                    if name then
                        local traced = module_trace
                        -- sed -n "max(1,i-3),(i-1)p": for i == 1 that range prints line 1 itself.
                        for k = math.max(1, i - 3), math.max(1, i - 1) do
                            local p = L[k] or ""
                            if p:find("//%s*@trace%s+spec:") or p:find("#!?%[%s*@trace%s+spec:") then traced = true end
                        end
                        if not traced then found[#found + 1] = file .. ":" .. i .. " " .. name end
                    end
                end
            end
        end
    end
    for _, v in ipairs(found) do err("ENFORCE_TRACE: " .. v .. " missing @trace") end
end

print("")
print("validate-traces: " .. errors .. " error(s), " .. warnings .. " warning(s)")
local tally = "errors=" .. errors .. ",warnings=" .. warnings
if WARN_ONLY or errors == 0 then verdict.emit("ok:validate-traces:" .. tally, 0) end
verdict.emit("violation:validate-traces:" .. tally, 1)
