#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:ci-release, order:1334-57at, order:1333-jpq5, order:1329-m8dk, order:2648-szu8
--
-- census-litmus-step-enforcement.lua — how many litmus steps does the runner
-- actually ENFORCE, and can a suite reach them? Ported from
-- scripts/census-litmus-step-enforcement.sh (2648-szu8): the same table and the
-- same --list-* lines, plus one final verdict line.
--
-- A step is ENFORCED when it carries assert_exit, assert_output_contains,
-- assert_output_matches, assert_output_nonempty or success_pattern: the keys
-- scripts/run-litmus-test.sh implements. expected_behavior alone is prose the
-- runner never compares. An ENFORCED step is REACHABLE when its file's name is
-- bound in openspec/litmus-bindings.yaml and the file is not `phase: retired`;
-- otherwise nothing runs it and its assertion is INERT (1334-57at measured 53
-- of 244 that way at 3048e72dc).
--
-- UNENFORCED steps that state an expected_behavior are bucketed: a declared
-- reason (`# unenforced:` inside the step), mentions "succeed", a long sentence
-- (more than 60 characters), anything else. The CLOSURE FIGURE is the long
-- sentences outside a declared reason in REACHABLE files.
--
-- The scan reproduces the shell tool's awk pass exactly, quirks included: the
-- files are ONE line stream, so a step still open at the end of a file is
-- closed by the next file's first top-level key and keeps its own file and line;
-- only a step's FIRST expected_behavior counts; quotes are stripped once at
-- each end. Files are taken in byte order (the shell's glob followed the
-- caller's locale), which moves only the order of --list-* lines.
--
-- The root is this process's repository: the checkout, or TILLANDSIAS_REPO_ROOT
-- when a fixture points the census at a scratch tree.
--
-- Usage: tillandsias-plan script run scripts/lua/census-litmus-step-enforcement.lua -- [--list-long|--list-succeed|--list-named]
-- Verdict: ok:census-litmus-step-enforcement:<files> files (0)
--        | blocked:census:no-bound-names-read-from-litmus-bindings.yaml (2)

local TESTS_DIR = "openspec/litmus-tests"
local mode = "table"
local a1 = arg[1] or ""
if a1 == "--list-long" then mode = "long"
elseif a1 == "--list-succeed" then mode = "succeed"
elseif a1 == "--list-named" then mode = "named"
elseif a1 ~= "" then
    verdict.blocked("census-litmus-step-enforcement:usage", "usage: census-litmus-step-enforcement.lua -- [--list-long|--list-succeed|--list-named]")
end

local function lines_of(s)
    local out = {}
    if s == nil or s == "" then return out end
    for l in (s .. (s:sub(-1) == "\n" and "" or "\n")):gmatch("(.-)\n") do out[#out + 1] = l end
    return out
end

-- The bound names: the second field of every "  - litmus:" line.
local bound = {}
local any_bound = false
for _, l in ipairs(lines_of(fs.exists("openspec/litmus-bindings.yaml") and fs.read("openspec/litmus-bindings.yaml") or "")) do
    if l:find("^  %- litmus:") then
        local f2 = l:match("^%s*%S+%s+(%S+)")
        if f2 then bound[f2] = true; any_bound = true end
    end
end
if not any_bound then
    verdict.blocked("census:no-bound-names-read-from-litmus-bindings.yaml",
        "why: no '  - litmus:<name>' binding was read from openspec/litmus-bindings.yaml, so every file would read as unreachable and the census would report a false zero\n"
        .. "remedy: run from a checkout whose openspec/litmus-bindings.yaml exists and declares litmus bindings, then re-run this census")
end

local files = {}
local names = fs.list(TESTS_DIR) or {}
for _, n in ipairs(names) do
    if n:sub(1, 1) ~= "." and n:sub(-5) == ".yaml" then files[#files + 1] = TESTS_DIR .. "/" .. n end
end
table.sort(files)

local body = {}
local reach = {}
for _, f in ipairs(files) do
    local s = fs.read(f) or ""
    body[f] = s
    local name
    for _, l in ipairs(lines_of(s)) do
        if l:sub(1, 5) == "name:" then name = (l:gsub("^name: *", "", 1)):gsub("[ \r]", ""); break end
    end
    if name and name ~= "" and bound[name] then
        local retired = false
        for _, l in ipairs(lines_of(s)) do
            if l:match("^phase: *retired *$") then retired = true; break end
        end
        if not retired then reach[f] = true end
    end
end

local c = { files = 0, steps = 0, with_eb = 0, n_enf = 0, n_enf_reach = 0, n_enf_inert = 0, n_unenf = 0,
    unenf_no_eb = 0, unenf_eb = 0, b_named = 0, b_succeed = 0, b_long = 0, b_long_reach = 0, b_other = 0 }
local listed = {}
local in_step, enforced, eb_line, eb_val, named_here, eb_file, eb_lineno = false, false, "", "", false, "", 0

local function charlen(s)
    local n = utf8.len(s)
    return n or #s
end

local function flush_step()
    if not in_step then return end
    c.steps = c.steps + 1
    local has_eb = eb_line ~= ""
    if has_eb then c.with_eb = c.with_eb + 1 end
    if enforced then
        c.n_enf = c.n_enf + 1
        if reach[eb_file] then c.n_enf_reach = c.n_enf_reach + 1 else c.n_enf_inert = c.n_enf_inert + 1 end
        return
    end
    c.n_unenf = c.n_unenf + 1
    if not has_eb then c.unenf_no_eb = c.unenf_no_eb + 1; return end
    c.unenf_eb = c.unenf_eb + 1
    if named_here then
        c.b_named = c.b_named + 1
        if mode == "named" then listed[#listed + 1] = eb_file .. ":" .. eb_lineno end
        return
    end
    if eb_val:find("succeed", 1, true) then
        c.b_succeed = c.b_succeed + 1
        if mode == "succeed" then listed[#listed + 1] = eb_file .. ":" .. eb_lineno end
    elseif charlen(eb_val) > 60 then
        c.b_long = c.b_long + 1
        if reach[eb_file] then c.b_long_reach = c.b_long_reach + 1 end
        if mode == "long" then listed[#listed + 1] = eb_file .. ":" .. eb_lineno end
    else
        c.b_other = c.b_other + 1
    end
end

local ASSERT = { "assert_exit", "assert_output_contains", "assert_output_matches", "assert_output_nonempty", "success_pattern" }

for _, f in ipairs(files) do
    local ls = lines_of(body[f])
    if #ls > 0 then c.files = c.files + 1 end
    for fnr, l in ipairs(ls) do
        if l:match("^%s*%-%s+step:") then
            flush_step()
            in_step, enforced, eb_line, eb_val, named_here = true, false, "", "", false
            eb_file, eb_lineno = f, fnr
        elseif in_step then
            if l:match("^[A-Za-z_][A-Za-z0-9_-]*:") then
                flush_step(); in_step = false
            else
                if l:match("^%s*#%s*unenforced:") then named_here = true end
                local key = l:match("^%s*([%a_]+):")
                if key then for _, k in ipairs(ASSERT) do if key == k then enforced = true end end end
                if eb_line == "" and l:match("^%s*expected_behavior:") then
                    eb_line = l
                    eb_val = (l:gsub("^%s*expected_behavior:%s*", "", 1)):gsub("^[\"']", "", 1)
                    eb_val = eb_val:gsub("[\"']$", "", 1)
                    eb_lineno = fnr
                end
            end
        end
    end
end
flush_step()

if mode ~= "table" then
    for _, x in ipairs(listed) do print(x) end
else
    local function row(fmt, v) print(string.format(fmt, v)) end
    row("  files                                      %6d", c.files)
    row("  step blocks                                %6d", c.steps)
    row("    with an expected_behavior                %6d", c.with_eb)
    row("  ENFORCED   (assert_* or success_pattern)   %6d", c.n_enf)
    row("    ENFORCED-REACHABLE (a suite runs it)     %6d", c.n_enf_reach)
    row("    ENFORCED-INERT     (nothing runs it)     %6d", c.n_enf_inert)
    row("  UNENFORCED (none)                          %6d", c.n_unenf)
    row("    without expected_behavior                %6d", c.unenf_no_eb)
    row("    with expected_behavior                   %6d", c.unenf_eb)
    print("  UNENFORCED + expected_behavior, by bucket:")
    row("    mentions \"succeed\"                       %6d", c.b_succeed)
    row("    long sentence (>60 chars)                %6d", c.b_long)
    row("    named reason (declared unadjudicable)  %6d", c.b_named)
    row("    anything else                            %6d", c.b_other)
    print("                                             ------")
    row("    sum                                      %6d", c.b_succeed + c.b_long + c.b_other + c.b_named)
    print("")
    row("  CLOSURE FIGURE, long OUTSIDE named-reason, REACHABLE only: %d", c.b_long_reach)
    row("  (same figure counting inert files too:                     %d)", c.b_long)
    local h = proc.run{ argv = { "git", "rev-parse", "HEAD" }, timeout_ms = 10000 }
    local commit = text.trim(h.stdout or "")
    if not h.ok or commit == "" then commit = "unknown" end
    print("  commit: " .. commit)
end
verdict.emit(string.format("ok:census-litmus-step-enforcement:%d files", c.files), 0)
