#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:ci-release, order:1349-tdpg, order:2646-6z7d
--
-- census-admitted-missing-evidence.lua — how old is our self-flagged evidence
-- debt? Ported from scripts/census-admitted-missing-evidence.sh (2646-6z7d)
-- with the same patterns, listing and final line. The reasoning below is the
-- shell tool's, kept because it is why the patterns look the way they do.
--
-- THE QUESTION. This tree has ratchets for ghost traces, unreferenced added
-- tests, litmus reachability and unbound litmus. Every one checks WIRING. Not
-- one can check whether a stated PREMISE was ever true.
--
-- THE SPECIMEN (591-33s6, tray page cap). A constant carried "Nobody has yet
-- measured a real fleet repo count against a real screen, so it stays at 10
-- until someone does." for seven weeks. The operator measured it in one
-- minute and the premise was false. SELF-FLAGGED EVIDENCE DEBT HAS NO OWNER BY
-- CONSTRUCTION (esme-windows): honesty is not a task, and nothing ages it.
--
-- WHAT THIS PRINTS IS AN AGE, NOT A SENTENCE, oldest first: "unmeasured" is a
-- fact about the code; the same note being 214 days old is a fact about us.
--
-- THE FLOOR. It finds only premises somebody FLAGGED; a 0 means "nobody
-- admitted one", never "no unmeasured premises". It is anti-correlated with
-- care (the more scrupulous the author, the more they appear), so it stays a
-- report and never a ranking of people. Measured 2026-09-22: of six hits one
-- was real debt; the rest were MAXIMS (a general rule phrased with a subject
-- who has not checked) and POST-MORTEMS (a comment quoting a since-measured
-- admission). The residue is left: narrowing far enough to drop a maxim would
-- drop the specimen, which is phrased identically.
--
-- REPORT, NEVER A GATE. Exit is ALWAYS 0 (1338-x5rq's 187 suppressions: gate
-- on honest admissions and people stop writing them).
--
-- THE PATTERNS each carry their own negation or deferral ("nobody has", "not
-- yet", "until someone"): a bare `measured` matches the decoy, which says "we
-- measured this and someone verified it". Deliberately absent: bare TODO/FIXME
-- (task debt, not evidence debt); bare `unverified` (a live verdict prefix in
-- check-credential-channel.sh); bare `unmeasured`, `not verified` and `this is
-- an assumption` (the first pattern set answered 64 on this tree, mostly prose
-- ABOUT measurement discipline). Kept: forms where a person says the checking
-- has not happened, which a maxim cannot satisfy.
--
-- ONE ADMISSION, NOT ONE LINE: matches within 3 lines in one file are one hit
-- (the specimen wraps over two lines), aged by its OLDEST line, because an
-- admission is as old as the day it was first admitted.
--
-- Comment-bearing sources only (.rs .sh .yaml .yml .toml, tracked): a .md
-- match usually describes the problem rather than committing it. The census
-- and its shell predecessor are skipped: both quote the patterns.
--
-- Not a git work tree (or --root unusable): 0 hits. The shell tool fell back to
-- `find` there; its only caller always hands it a repository.
--
-- Grammar (final line on stdout, nothing after it):
--   ^ok:admitted-missing-evidence:[0-9]+ hits, oldest [0-9]+d$
--
-- Usage: tillandsias-plan script run scripts/lua/census-admitted-missing-evidence.lua -- [--root DIR] [--quiet]

local ROOT, quiet = nil, false
local i = 1
while i <= #arg do
    if arg[i] == "--root" then ROOT = arg[i + 1]; i = i + 2
    elseif arg[i] == "--quiet" then quiet = true; i = i + 1
    else i = i + 1 end
end

local function done(hits, oldest)
    verdict.emit(string.format("ok:admitted-missing-evidence:%d hits, oldest %dd", hits, oldest), 0)
end

local function git(args, ms)
    local argv = { "git" }
    if ROOT then argv[2] = "-C"; argv[3] = ROOT end
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run{ argv = argv, timeout_ms = ms or 60000 }
end

local top = git({ "rev-parse", "--show-toplevel" }, 10000)
if not top.ok then done(0, 0) end
ROOT = text.trim(top.stdout or "")

local PATTERNS = table.concat({
    "nobody has (yet )?(measured|checked|verified|tested)",
    "no ?one has (yet )?(measured|checked|verified|tested)",
    "(has|have) not (yet )?been (measured|checked|benchmarked)",
    "(is|are|was|were) not yet (measured|checked|benchmarked)",
    "until (someone|somebody) (does|checks|measures|tests)",
    "assumed,? (not|rather than) measured",
    "unmeasured on this host",
    "(we|i) (assume|am assuming) (this|that|it) (is|will|does)",
}, "|")

-- One git grep over the tracked comment-bearing sources: worktree content of
-- tracked files, path order, the same ERE the shell handed grep -nEi.
local g = git({ "grep", "-n", "-I", "-i", "-E", "-e", PATTERNS, "--",
    "*.rs", "*.sh", "*.yaml", "*.yml", "*.toml" }, 120000)

local now = math.floor(time.now_ms() / 1000)
local rows, hits, oldest = {}, 0, 0
local prev_f, prev_line, group_days = "", -99, 0

local function age(f, lineno)
    local b = git({ "blame", "-L", lineno .. "," .. lineno, "--porcelain", "--", f }, 30000)
    local ts = tonumber(((b.stdout or ""):match("\nauthor%-time (%d+)")) or "")
    if not ts then return 0 end
    return (now - ts) // 86400
end

for _, l in ipairs(text.lines(g.stdout or "")) do
    local f, n, body = l:match("^(.-):(%d+):(.*)$")
    local lineno = tonumber(n or "")
    if f and lineno and not f:find("/census%-admitted%-missing%-evidence%.sh$")
        and not f:find("/census%-admitted%-missing%-evidence%.lua$") then
        local stripped = body:match("^%s*(.*)$")
        local first = stripped:sub(1, 1)
        if stripped:sub(1, 2) == "//" or first == "#" or first == "*" or stripped:sub(1, 2) == "/*" then
            local days = age(f, lineno)
            if f == prev_f and lineno - prev_line <= 3 then
                prev_line = lineno
                if days > group_days then group_days = days end
            else
                prev_f, prev_line, group_days = f, lineno, days
                if days > oldest then oldest = days end
                hits = hits + 1
                rows[#rows + 1] = string.format("%08d\t%dd\t%s:%d\t%s", days, days, f, lineno, stripped:sub(1, 100))
            end
        end
    end
end

if not quiet and hits > 0 then
    -- OLDEST FIRST, as `sort -rn`: by the zero-padded age, ties by the whole
    -- line, descending. Then the padded key is cut away.
    table.sort(rows, function(a, b) return a > b end)
    for _, r in ipairs(rows) do print((r:gsub("^%d+\t", ""))) end
end
done(hits, oldest)
