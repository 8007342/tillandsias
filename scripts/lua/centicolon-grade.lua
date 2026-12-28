#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1395-88tp, order:1572-nqx5, order:1247-amcu, order:1670-gcwu, order:2892-yijb
-- @env TILLANDSIAS_REPO_ROOT TILLANDSIAS_PLAN_BIN TILLANDSIAS_CENTICOLON_DIR TILLANDSIAS_TIMING_LOG
-- @env TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- centicolon-grade.lua — run the CentiColon pipeline and print one verdict:
-- extractor -> static grader -> results stream -> observed grader.
-- Ported from centicolon-grade.sh.
--
-- Usage: tillandsias-plan script run scripts/lua/centicolon-grade.lua
--   TILLANDSIAS_REPO_ROOT=<dir>      grade another corpus (give this script's absolute path)
--   TILLANDSIAS_CENTICOLON_DIR=<dir> where the outputs go, inside the graded root
--   TILLANDSIAS_TIMING_LOG=<file>    the results to read
--
-- The stages are predicates that cannot list a directory or read outside the
-- root, so their inputs are gathered here. Outputs, in target/centicolon:
-- obligations.json, static.json, results.jsonl (the timing-log records that
-- carry a digest), grade.json, and each stage's whole stderr as <stage>.stderr.
--
-- Verdict:
--   ok:centicolon-grade:R=<n> satisfied=<n> denominator=<n> ...      0
--   skip:centicolon-grade:unmeasured                                 0
--       after the line unmeasured:centicolon-grade:<fields> reason=<why>: no
--       requirement key resolved, so R = denominator by construction
--   blocked:centicolon-grade:<why>                                   1
--       with `  why:` and `  remedy:` on stderr (1247-amcu)
-- Static refusals are warn:centicolon-grade: lines before the verdict; the
-- grade is still computed.

local kit = require("common.fixture")
local LUA = (arg[0] or "scripts/lua/centicolon-grade.lua"):gsub("/[^/]+$", "")
local function setting(name)
    local v = env.get(name) or ""
    return v ~= "" and v or nil
end
local PLAN = kit.plan_binary()

local function blocked(reason, why, remedy)
    log.raw("  why: " .. why)
    log.raw("  remedy: " .. remedy)
    verdict.emit("blocked:centicolon-grade:" .. reason, 1)
end

if PLAN == "" then
    blocked("no-runnable-plan-binary", "the stages run as tillandsias-plan predicates, and no runnable tillandsias-plan was found",
        "cargo build --release -p tillandsias-plan, or set TILLANDSIAS_PLAN_BIN to an existing binary")
end

local ROOT = setting("TILLANDSIAS_REPO_ROOT") or kit.repo_root()
ROOT = ROOT:gsub("(.)/+$", "%1")
local OUT = setting("TILLANDSIAS_CENTICOLON_DIR") or "target/centicolon"
if OUT == ROOT then OUT = "."
elseif OUT:sub(1, #ROOT + 1) == ROOT .. "/" then OUT = OUT:sub(#ROOT + 2)
elseif OUT:find("^/") or OUT:find("^%a:[/\\]") then
    blocked("out-dir-outside-root:" .. OUT,
        "the stages read each other's output through fs.read, which refuses any path outside the graded root " .. ROOT,
        "TILLANDSIAS_CENTICOLON_DIR=target/centicolon (or any path under " .. ROOT .. ", relative or absolute), or unset it")
end
if not pcall(fs.mkdir, OUT) then
    blocked("cannot-create:" .. OUT, "the output dir could not be created under " .. ROOT,
        "make " .. ROOT .. "/" .. OUT .. " creatable (a file at that path, or a read-only tree, blocks it), or set TILLANDSIAS_CENTICOLON_DIR to another path under " .. ROOT)
end

-- ---- one stage --------------------------------------------------------------
-- A predicate answers on stderr: one `<stage>:<json>` line and its verdict
-- lines. Returns the verdict lines; a stage that died without one returns its
-- first error line, so the blocked reason names the cause (1572-nqx5).
local function stage(short, name, class, argument, outfile)
    local r = proc.run{ argv = { PLAN, "predicate", LUA .. "/" .. name .. ".lua", "--class", class, "--arg", argument },
        env = { TILLANDSIAS_REPO_ROOT = ROOT }, timeout_ms = 0, capture_bytes = 256 * 1024 * 1024 }
    local payload, verdicts, all, first = {}, {}, {}, nil
    for _, l in ipairs(text.lines(r.stderr or "")) do
        l = l:gsub("^%[lua%-predicate%] ", "")
        all[#all + 1] = l
        if not first and l ~= "" then first = l end
        if l:sub(1, #name + 1) == name .. ":" then payload[#payload + 1] = l:sub(#name + 2) .. "\n" end
        if l:find("^ok:") or l:find("^unmeasured:") or l:find("^refused:") or l:find("^blocked:") then verdicts[#verdicts + 1] = l end
    end
    fs.write(OUT .. "/" .. name .. ".stderr", table.concat(all, "\n") .. "\n")
    fs.write(OUT .. "/" .. outfile, table.concat(payload))
    if #verdicts == 0 and not r.ok then verdicts[1] = "error:" .. (first or r.why or tostring(r.status)) end
    local answered = #payload > 0
    if short == "extractor" then
        local ok = false
        for _, v in ipairs(verdicts) do ok = ok or v:find("^ok:") ~= nil end
        answered = answered and ok
    end
    if not answered then
        blocked(short .. ":" .. (verdicts[1] or ""),
            "the " .. short .. " stage (scripts/lua/" .. name .. ".lua) wrote no output; the reason after '" .. short .. ":' is its first verdict or error line",
            "read its full stderr in " .. OUT .. "/" .. name .. ".stderr, fix what it names, and re-run")
    end
    return verdicts
end
-- `ls` because fs.list names files only, and the specs are directories: -p
-- marks them with a slash, -L follows a link to one.
local function names(dir, pattern)
    local list = {}
    for _, n in ipairs(text.lines(proc.run{ argv = { "ls", "-1Lp", ROOT .. "/" .. dir } }.stdout or "")) do
        n = n:match(pattern)
        if n then list[#list + 1] = n end
    end
    table.sort(list)
    return list
end

-- ---- extractor and static grader --------------------------------------------
local SPECS, TESTS = "openspec/specs", "openspec/litmus-tests"
local dirs = names(SPECS, "^(.+)/$")
stage("extractor", "centicolon-extract", "cacheable", #dirs > 0 and table.concat(dirs, ",") .. "," or "", "obligations.json")
local files = names(TESTS, "^(.+%.yaml)$")
for i, n in ipairs(files) do files[i] = TESTS .. "/" .. n .. "," end
-- The list goes in a file: as an argument it is longer than a Windows command line may be (2860-2xge).
fs.write(OUT .. "/litmus-files.txt", table.concat(files))
for _, v in ipairs(stage("static", "centicolon-grade-static", "cacheable", OUT .. "/obligations.json|@" .. OUT .. "/litmus-files.txt", "static.json")) do
    local refusal = v:match("^refused:centicolon%-grade%-static:(.*)$")
    if refusal then out.line("warn:centicolon-grade:" .. refusal) end
end

-- ---- the results stream -----------------------------------------------------
-- The log is outside the root in a worktree, so fs.read may not reach it. The
-- records are larger than the runner's default capture (12 MB on yoga), and a
-- clipped stream would grade an obligation as unrun: take it whole or refuse.
local log_path = setting("TILLANDSIAS_TIMING_LOG")
    or text.trim(proc.run{ argv = { PLAN, "metrics-log-path", "tillandsias-timing.jsonl", ROOT } }.stdout or "")
local results = ""
if log_path ~= "" then
    local r = proc.run{ argv = { "grep", "-F", '"digest":"', log_path }, timeout_ms = 0, capture_bytes = 1024 * 1024 * 1024 }
    if r.ok then results = r.stdout
    elseif r.status ~= "exited" or r.code == 0 then
        blocked("results-not-read:" .. log_path, "the timing log's records could not be read whole: " .. tostring(r.why or r.status),
            "shorten or move the log, or set TILLANDSIAS_TIMING_LOG to another one")
    end -- grep 1 is no record, 2 is no log: both grade as nothing recorded
end
fs.write(OUT .. "/results.jsonl", results)

-- ---- observed grader ----------------------------------------------------------
for _, v in ipairs(stage("observed", "centicolon-grade-observed", "observing", OUT .. "/static.json|" .. OUT .. "/results.jsonl", "grade.json")) do
    local word, rest = v:match("^(%a+):centicolon%-grade%-observed:(.*)$")
    if word == "ok" then verdict.emit("ok:centicolon-grade:" .. rest, 0) end
    if word == "unmeasured" then
        out.line("unmeasured:centicolon-grade:" .. rest)
        verdict.emit("skip:centicolon-grade:unmeasured", 0)
    end
end
blocked("observed-no-verdict", "the observed grader wrote grade.json but printed neither ok: nor unmeasured:, so there is no grade to report",
    "read " .. OUT .. "/centicolon-grade-observed.stderr; the grader's verdict contract is in scripts/lua/centicolon-grade-observed.lua")
