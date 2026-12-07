-- @env PATH HOME
-- @trace spec:ci-release, order:622-rmit, order:2657-t7fb
--
-- scan-litmus-expression-pinning.lua — rank litmus steps that pin an EXPRESSION
-- rather than a PROPERTY. Ported from scripts/scan-litmus-expression-pinning.sh
-- (2657-t7fb): the same candidate and summary lines, then one verdict line.
--
-- WHY (622-rmit, approved by The Tlatoani 2026-08-09). A guard should assert
-- what must be TRUE, not how it is currently WRITTEN. On 2026-08-09 three steps
-- went red in one --ci-full run with no guarded property violated: two from
-- 619-vwau moving a `&` onto an enclosing subshell, one from 621-2re2 moving a
-- default into a `case`. With push CI removed (599-w5jd) the local gate is the
-- only verification left, and false reds train agents to treat reds as noise.
--
-- SCOPE. This RANKS candidates; it fixes nothing and fails nothing. Enforcement
-- on ADDED steps is scripts/lua/check-litmus-expression-pinning-added.lua. A high
-- score is a smell, not a verdict: some steps legitimately assert that an exact
-- string is present.
--
-- A step is a CANDIDATE when its command is a literal grep (`grep ... -F`) AND it
-- pins a source file by extension. Its score adds one per signal:
--   literal-grep  `grep [^|]*-[A-Za-z]*F`
--   no-exec       no scripts/*.sh, ./build.sh, target/release/, cargo, tillandsias-<x>, bash -c
--   no-negative   the file names no negative control
--   src-pinned    a .sh/.rs/.ps1/.yml/.yaml/.toml path
--   long-literal  a single-quoted literal of 40+ characters
--
-- GRAMMAR. One line per candidate, highest score first, then by test name and
-- step index:
--   candidate\t<score>\t<test-name>\t<step-index>\t<signals>\t<step-title>
-- then exactly one summary line, then the verdict:
--   summary\tsteps=<n>\tcandidates=<n>\tfiles=<n>
--   ok:litmus-expression-pinning-scan:<candidates> candidates (0)
--
-- Usage: tillandsias-plan script run scripts/lua/scan-litmus-expression-pinning.lua -- [LITMUS_DIR]

local DIR = arg[1] or "openspec/litmus-tests"

local function finish(steps, cands, files)
    print(string.format("summary\tsteps=%d\tcandidates=%d\tfiles=%d", steps, cands, files))
    verdict.emit(string.format("ok:litmus-expression-pinning-scan:%d candidates", cands), 0)
end

local names, ok = fs.list(DIR)
if not ok then finish(0, 0, 0) end

local files = {}
for _, n in ipairs(names) do
    if n:sub(1, 1) ~= "." and n:sub(-5) == ".yaml" then files[#files + 1] = DIR .. "/" .. n end
end
table.sort(files)

-- The lines `read -r` sees: every newline-terminated line. A last line with no
-- newline is never read by the shell's loop, so it is not read here either.
local function read_lines(s)
    local out = {}
    for l in s:gmatch("([^\n]*)\n") do out[#out + 1] = l end
    return out
end

local NEG = { "negative control", "neg-", "negative_control", "must fail", "really is present" }
local EXEC = { "scripts/[a-z0-9%-]+%.sh", "%./build%.sh", "target/release/", "cargo ", "tillandsias%-[a-z]+ ", "bash %-c" }
local EXTS = { "sh", "rs", "ps1", "yml", "yaml", "toml" }

local function src_pinned(cmd)
    for _, e in ipairs(EXTS) do
        if cmd:find("%." .. e .. "[^a-z]") or cmd:find("%." .. e .. "$") then return true end
    end
    return false
end

local function long_literal(cmd)
    -- '[^']{40,}': two CONSECUTIVE quotes with 40+ characters between them.
    local prev
    for i = 1, #cmd do
        if cmd:sub(i, i) == "'" then
            if prev and i - prev - 1 >= 40 then return true end
            prev = i
        end
    end
    return false
end

local rows = {}
local steps, cands, nfiles = 0, 0, 0
for _, f in ipairs(files) do
    nfiles = nfiles + 1
    local body = fs.read(f) or ""
    local test_name
    for _, l in ipairs(read_lines(body .. (body:sub(-1) == "\n" and "" or "\n"))) do
        local v = l:match("^name:%s*(.*)$")
        if v then test_name = v; break end
    end
    if not test_name or test_name == "" then test_name = f:match("([^/]+)%.yaml$") end
    local lower = body:lower()
    local has_negative = false
    for _, n in ipairs(NEG) do if lower:find(n, 1, true) then has_negative = true end end
    local idx, current = 0, ""
    for _, line in ipairs(read_lines(body)) do
        local s = line:find("- step:", 1, true)
        local c = line:find("command:", 1, true)
        if s then
            idx = idx + 1
            current = line:sub(s + #"- step:")
            current = current:gsub('^%s*"', "", 1):gsub('"%s*$', "", 1)
            steps = steps + 1
        elseif c and idx > 0 then
            local cmd = line:sub(c + #"command:")
            local score, sig = 0, ""
            local literal = cmd:find("grep [^|]*%-[A-Za-z]*F") ~= nil
            if literal then score = score + 1; sig = sig .. ",literal-grep" end
            local exec = false
            for _, p in ipairs(EXEC) do if cmd:find(p) then exec = true end end
            if not exec then score = score + 1; sig = sig .. ",no-exec" end
            if not has_negative then score = score + 1; sig = sig .. ",no-negative" end
            local pinned = src_pinned(cmd)
            if pinned then score = score + 1; sig = sig .. ",src-pinned" end
            if long_literal(cmd) then score = score + 1; sig = sig .. ",long-literal" end
            if literal and pinned then
                rows[#rows + 1] = { score = score, name = test_name, idx = idx,
                    line = string.format("%d\t%s\t%d\t%s\t%s", score, test_name, idx, sig:sub(2), current) }
                cands = cands + 1
            end
        end
    end
end

-- sort -k1,1nr -k2,2 -k3,3n, then the whole line as the last resort.
table.sort(rows, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.name ~= b.name then return a.name < b.name end
    if a.idx ~= b.idx then return a.idx < b.idx end
    return a.line < b.line
end)
for _, r in ipairs(rows) do print("candidate\t" .. r.line) end
finish(steps, cands, nfiles)
