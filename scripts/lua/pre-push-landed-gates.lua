-- @trace order:2529-lgat
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_LANDED_GATES_HOST
--
-- pre-push-landed-gates.lua: one entry, run before a hand-off, for the checks
-- the land queue will run. It replaces a by-hand list (about ten check-*.lua,
-- cargo fmt, then ./build.sh --preflight with each refusal put down to the host
-- by eye).
--
-- WHY (2529-lgat, from the 2026-12-01 velocity retro). Most evictions on the
-- Windows hosts were Linux-only checks the host never ran before pushing, for
-- example fmt on cfg(windows) code or manifest-dir-env. A native preflight on
-- msys runs out its deadline: yolanda, 2026-12-02, ran 211 checks, left 144
-- unrun at the deadline, and refused 18. So on Windows the preflight runs in
-- the WSL builder distro, the Linux regime the queue uses. That is the
-- re-exec build.sh already does when TILLANDSIAS_SKIP_WSL2 is unset. The entry
-- drops that variable and then asserts the re-exec happened, because a native
-- run that quietly did not re-exec reads exactly like a clean one.
--
-- EXPECTED REFUSALS. scripts/landed-gates-expected-refusals.txt has one line
-- per refusal that a host is known to give for a reason that is not the diff's
-- fault. A line is `<scope> <decider-file> <reason...>`, and # starts a comment.
-- The scope is a platform (linux, macos, windows), a host name, or `*`. A
-- declared refusal is reported as expected:, not as red. A declaration that
-- did not fire is reported as unfired:, which is advisory and never red.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/pre-push-landed-gates.lua
--   tillandsias-plan script run scripts/lua/pre-push-landed-gates.lua -- --classify <preflight-log> [--platform P] [--host H]
-- --classify skips fmt and preflight and judges a saved preflight log. It is
-- the fixture's door, and the door for re-reading a run you already have.
--
-- Output, one line each:
--   expected:landed-gates:<decider>:<reason>
--   red:landed-gates:<decider>               (a refusal nobody declared)
--   red:landed-gates:cargo-fmt               (cargo fmt --all --check failed)
--   unfired:landed-gates:<decider>           (declared, did not refuse)
-- then the verdict:
--   ok:landed-gates:expected=<n>             rc 0
--   degraded:landed-gates:expected=<n>:unanswered=<n>   rc 0 (no red, but that many
--                                            guards did not examine the tree)
--   violation:landed-gates:red=<n>           rc 1
--   could-not-run:landed-gates:<why>         rc 2

local fixture = require "common.fixture"
local DECL = "scripts/landed-gates-expected-refusals.txt"

local A = {}
for i = 1, #arg do A[#A + 1] = arg[i] end
local classify_log, platform_arg, host_arg
local i = 1
while i <= #A do
    local a = A[i]
    if a == "--classify" then classify_log = A[i + 1]; i = i + 2
    elseif a == "--platform" then platform_arg = A[i + 1]; i = i + 2
    elseif a == "--host" then host_arg = A[i + 1]; i = i + 2
    else verdict.emit("could-not-run:landed-gates:usage:" .. a, 2) end
end

local BASH = fixture.posix_shell("/bin/bash")
local WINDOWS = fixture.posix_shell() ~= "bash"

local function platform()
    if platform_arg then return platform_arg end
    if WINDOWS then return "windows" end
    local r = proc.run({ argv = { "uname", "-s" } })
    if (r.stdout or ""):match("^Darwin") then return "macos" end
    return "linux"
end
local function host()
    if host_arg then return host_arg end
    local h = env.get("TILLANDSIAS_LANDED_GATES_HOST")
    if h and h ~= "" then return h end
    local r = proc.run({ argv = { "hostname" } })
    return ((r.stdout or ""):match("^%s*(%S+)") or ""):lower()
end

local PLATFORM, HOST = platform(), host()

-- The declarations that apply here.
local declared = {}
local text_decl = fs.read(DECL)
if not text_decl then verdict.emit("could-not-run:landed-gates:no-declaration-file:" .. DECL, 2) end
for _, l in ipairs(text.lines(text_decl)) do
    local body = l:gsub("#.*$", "")
    local scope, file, reason = body:match("^%s*(%S+)%s+(%S+)%s*(.-)%s*$")
    if scope and (scope == "*" or scope == PLATFORM or scope:lower() == HOST) then
        declared[file] = (reason ~= "" and reason) or "declared"
    end
end

local reds, expected = {}, 0
local log

if classify_log then
    log = fs.read(classify_log)
    if not log then verdict.emit("could-not-run:landed-gates:no-log:" .. classify_log, 2) end
else
    -- cargo fmt first: it is a second, and it is the most common eviction.
    local f = proc.run({ argv = { "cargo", "fmt", "--all", "--check" }, timeout_ms = 600000 })
    if f.status ~= "exited" or f.code ~= 0 then reds[#reds + 1] = "cargo-fmt" end

    local opts = { argv = { BASH, "./build.sh", "--preflight" }, timeout_ms = 3600000 }
    if WINDOWS then opts.env_unset = { "TILLANDSIAS_SKIP_WSL2" } end
    local r = proc.run(opts)
    log = (r.stdout or "") .. "\n" .. (r.stderr or "")
    fs.write("target/work/landed-gates-preflight.log", log)
    if WINDOWS and not log:find("Re-execing inside", 1, true) then
        verdict.emit("could-not-run:landed-gates:preflight-did-not-reach-wsl", 2)
    end
end

-- Read the preflight's own lines. Its summary is the one with ran=; a log without
-- one is a preflight that never finished. Other ok:preflight: lines are notes.
local finished, counted, named, unanswered = false, 0, 0, 0
local function red(name) reds[#reds + 1] = name end
local seen = {}
for _, l in ipairs(text.lines(log)) do
    if l:match("^%a+:preflight:ran=") then
        finished = true
        counted = tonumber(l:match(" refused=(%d+)")) or 0
        for _, k in ipairs{ "skipped%-by%-deadline", "benched", "could%-not%-run" } do
            unanswered = unanswered + (tonumber(l:match(" " .. k .. "=(%d+)")) or 0)
        end
    elseif l:match("^refused:preflight:[%w%-]+:") or l:match("^refused:preflight:[%w%-]+ ") then
        -- The door itself refused: there is no guard file, and no summary follows.
        finished = true
        red(l:match("^refused:preflight:([%w%-]+)"))
    else
        if l:match("^refused:preflight:") then named = named + 1 end
        -- build.sh's label: the file without .sh, then any arguments in brackets.
        local file = l:match("^refused:preflight:([%w%._%-]+)")
            or l:match("^could%-not%-run:preflight:([%w%._%-]+)%[[^%]]*%]:")
            or l:match("^could%-not%-run:preflight:([%w%._%-]+):")
        if file and not seen[file] then
            seen[file] = true
            if declared[file] then
                expected = expected + 1
                out.line("expected:landed-gates:" .. file .. ":" .. declared[file])
            else
                reds[#reds + 1] = file
            end
        end
    end
end
if not finished then verdict.emit("could-not-run:landed-gates:preflight-gave-no-summary", 2) end
if counted > named then verdict.emit("could-not-run:landed-gates:refusals-unnamed:" .. (counted - named), 2) end

for _, r in ipairs(reds) do out.line("red:landed-gates:" .. r) end
local unfired = {}
for file in pairs(declared) do if not seen[file] then unfired[#unfired + 1] = file end end
table.sort(unfired)
for _, f in ipairs(unfired) do out.line("unfired:landed-gates:" .. f) end

if #reds > 0 then verdict.emit("violation:landed-gates:red=" .. #reds, 1) end
if unanswered > 0 then
    verdict.emit("degraded:landed-gates:expected=" .. expected .. ":unanswered=" .. unanswered, 0)
end
verdict.emit("ok:landed-gates:expected=" .. expected, 0)
