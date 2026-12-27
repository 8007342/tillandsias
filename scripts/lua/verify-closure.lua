#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_CLOSURE_TIMEOUT_S
-- @trace order:1443-qwpj, spec:meta-orchestration
--
-- verify-closure.lua <order> [--index <plan/index.yaml>] [--root <dir>]
--
-- Runs a packet's OWN verifiable_closure command(s) and compares the PRINTED
-- output with what the closure says it prints. This is the acceptance an
-- orchestrator runs instead of reading a delegate's "met" (operator ruling 2,
-- 2026-09-27). A delegate's report is NEVER an input: `--claim <anything>` is
-- accepted and ignored, so no caller can pass a verdict in.
-- The Lua verifier (2619-vcls). Its shell original is retired (2620-vcrt): same grammar, same verdict lines, same exits.
--
-- WHY: on 2026-09-27 a Haiku implementer reported 1437-gbwi "met" while its
-- own measurement read 76 s, then 70 s, against an "under 20 s" criterion, and
-- nothing between the report and the acceptance ran the closure.
--
-- VERDICTS (stdout; exit code in brackets):
--   ok:closure:<order>:<expected|rc=0>                           [0] one line per command
--   unmet:closure:<order>:expected=<E> measured=<M|none>          [1]
--   unmet:closure:<order>:rc=<n|timeout>                          [1] expected line present, rc wrong
--   unscoreable:closure:<order>:<why>                             [2] never ok
--     why = no-closure | declared | no-command-grammar | unsafe-command:<token>
--         | uncovered-criterion:<first words> | not-found | no-plan-binary
-- Exit 2 means the closure could not be scored AS WRITTEN. That is a refusal to
-- accept, not a pass: the orchestrator escalates, it does not accept.
-- One line per command, in order, as the .sh printed them. The runner carries the
-- exit code on the LAST line, so when a later command is ok and an earlier one is
-- unmet, the first unmet line moves to the end. The set of lines and the exit code
-- are unchanged.
--
-- EXTRACTION. A closure is prose plus commands. The RUNNABLE part is its leading
-- clause(s) in the scorable grammar the 977-448j guard already requires:
--   [VAR=value ...] (bash|sh) scripts/<x>.sh [args]  |  scripts/<x>.sh [args]
--   | (bash) ./build.sh [args]  |  cargo (test|run) [args]  |  litmus:<name>
-- each optionally followed by `prints <token>` and `[and] exits <n>` (or
-- `passes`); clauses chain with `and`. The EXPECTED output is the token after
-- `prints`; `<placeholder>` inside it (e.g. <n>, <key12>, <sha>) matches any
-- non-empty run of non-space characters. A stdout line satisfies it when one
-- of its whitespace-separated fields matches the whole expected token. The
-- expected rc is the number after `exits`, else 0.
--
-- WHAT IS REFUSED RATHER THAN GUESSED. A closure scores as `ok` only if EVERY
-- criterion is carried by a command, a printed token or an exit code. Text
-- after the parsed clauses is allowed only when it is an explanation: `where …`
-- (the arms a fixture checks), `PRE-FIX …`, or a parenthesis. Anything else —
-- "with every existing ok line unchanged", "duration_ms under 20,000", or a
-- standalone uppercase AND that opens a second criterion — is
-- uncovered-criterion. 1437-gbwi's closure is exactly this case: its command
-- exits 0 while its real criterion is a timing threshold, so a tool that
-- checked only the exit code would have repeated the misreport.
--
-- SAFETY. The command comes from ledger prose. It is split into argv and run
-- directly, never through a shell. A token carrying a shell metacharacter
-- (; | & $ ` < > ( ) quotes backslash) is refused.
--
-- TIMEOUT: TILLANDSIAS_CLOSURE_TIMEOUT_S (default 1800), enforced by the runner.
-- CWD: the repo root (or --root). The plan binary reads the ledger; no jq.

local fixture = require "common.fixture"
local ROOT_DEFAULT = fixture.repo_root()

local order, index, root = "", "", ""
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--index" then index = arg[i + 1] or ""; i = i + 2
    elseif a == "--root" then root = arg[i + 1] or ""; i = i + 2
    elseif a == "--claim" then io.stderr:write("note: --claim is ignored; the verdict depends only on the command's output\n"); i = i + 2
    elseif a:sub(1, 8) == "--claim=" then io.stderr:write("note: --claim is ignored; the verdict depends only on the command's output\n"); i = i + 1
    elseif a == "-h" or a == "--help" then
        local src = fs.read("scripts/lua/verify-closure.lua") or ""
        for line in src:gmatch("([^\n]*)\n") do
            if line:sub(1, 2) ~= "--" then break end
            out.line((line:gsub("^%-%- ?", "")))
        end
        verdict.emit("ok:verify-closure:help", 0)
    elseif a:sub(1, 1) == "-" then
        io.stderr:write("usage: verify-closure.lua <order> [--index F] [--root D]\n")
        verdict.emit("refused:verify-closure:usage:unknown-option:" .. a, 2)
    else
        if order ~= "" then
            io.stderr:write("usage: one <order>\n")
            verdict.emit("refused:verify-closure:usage:one-order", 2)
        end
        order = a; i = i + 1
    end
end
if order == "" then
    io.stderr:write("usage: verify-closure.lua <order> [--index F] [--root D]\n")
    verdict.emit("refused:verify-closure:usage:no-order", 2)
end
if root == "" then root = ROOT_DEFAULT end
if index == "" then index = root .. "/plan/index.yaml" end

local function refuse(why) verdict.emit("unscoreable:closure:" .. order .. ":" .. why, 2) end

local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if not PLAN or PLAN == "" then refuse("no-plan-binary") end
if PLAN:sub(1, 2) == "./" then PLAN = ROOT_DEFAULT .. "/" .. PLAN:sub(3) end

-- ── the folded closure text ─────────────────────────────────────────────────
local q = proc.run({ argv = { PLAN, "--index", index, "query", "--json", "--limit", "100000" }, timeout_ms = 300000 })
local okj, rows = pcall(json.parse, q.stdout or "")
if not okj or type(rows) ~= "table" then rows = {} end
local found, closure = false, nil
for _, r in ipairs(rows) do
    if type(r) == "table" and (tostring(r.order) == order or r.packet_id == order) then
        found = true
        if type(r.verifiable_closure) == "string" then closure = r.verifiable_closure end
        break
    end
end
if not found then refuse("not-found") end
if closure == nil or closure == "" or closure == "null" then refuse("no-closure") end

-- One line, single spaces: the grammar is about words, not layout.
local flat = closure:gsub("[\n\t]", " "):gsub(" +", " "):gsub("^ ", "")
if flat:match("^[Uu]nscoreable:") then refuse("declared") end

-- ── parse the leading clause(s) ─────────────────────────────────────────────
local words = {}
for w in flat:gmatch("%S+") do words[#words + 1] = w end
local n = #words
local VAR = "^[A-Z_][A-Z0-9_]*=%S*$"
local function scripts_sh(w) return w:sub(1, 8) == "scripts/" and w:sub(-3) == ".sh" end
local function is_start(w, nxt)
    if w == "bash" or w == "sh" then return scripts_sh(nxt) or nxt == "./build.sh" or nxt == "./build.sh," end
    if scripts_sh(w) or w == "./build.sh" or w:sub(1, 7) == "litmus:" then return true end
    if w == "cargo" then return nxt == "test" or nxt == "run" end
    return false
end
local STOP = { prints = 1, passes = 1, ["passes,"] = 1, ["passes."] = 1, exits = 1, ["and"] = 1, with = 1,
    where = 1, when = 1, over = 1, under = 1, within = 1, AND = 1 }
local function unsafe(w) return w:find("[;|&$`<>()'\"\\]") ~= nil end
local function chop(s, c) if s:sub(-1) == c then return s:sub(1, -2) end return s end

local cmds, expects, rcs = {}, {}, {}
i = 1
while i <= n do
    local j = i
    while j <= n and words[j]:match(VAR) do j = j + 1 end
    if not (j <= n and is_start(words[j], words[j + 1] or "")) then break end
    local cmd, k = {}, i
    while k <= n do
        local w = words[k]
        if k > j and STOP[w] then break end
        local last = false
        local c = w:sub(-1)
        if c == "," or c == "." or c == ";" then w = w:sub(1, -2); last = true end
        if w ~= "" then
            if unsafe(w) then refuse("unsafe-command:" .. w) end
            cmd[#cmd + 1] = w
        end
        k = k + 1
        if last then break end
    end
    -- litmus:<name> is run through the litmus runner.
    if #cmd >= 1 and cmd[1]:sub(1, 7) == "litmus:" then
        -- posix_shell, not a bare "bash": on native Windows that name is WSL's bash.exe (2246-fkea).
        cmd = { fixture.posix_shell(), "scripts/run-litmus-test.sh", cmd[1]:sub(8), "--compact" }
    end
    local expect, rc_want = "", "0"
    while k <= n do
        local w = words[k]
        if w == "prints" then
            expect = chop(chop(chop(words[k + 1] or "", ","), "."), ";"); k = k + 2
        elseif w == "exits" then
            rc_want = words[k + 1] or "0"; if rc_want == "" then rc_want = "0" end
            rc_want = chop(chop(rc_want, ","), "."); k = k + 2
        elseif w == "passes" or w == "passes," or w == "passes." then k = k + 1
        elseif w == "and" then
            -- "and exits 0" belongs to this clause; "and <command>" opens the next.
            if words[k + 1] == "exits" then k = k + 1 else break end
        else break end
    end
    if rc_want == "" or rc_want:find("%D") then refuse("uncovered-criterion:exits-" .. rc_want) end
    cmds[#cmds + 1] = cmd; expects[#expects + 1] = expect; rcs[#rcs + 1] = rc_want
    i = k
    -- chain: "and <command>" -> next clause
    local chained = false
    if i <= n and words[i] == "and" then
        local t = i + 1
        while t <= n and words[t]:match(VAR) do t = t + 1 end
        if t <= n and is_start(words[t], words[t + 1] or "") then i = i + 1; chained = true end
    end
    if not chained then break end
end
if #cmds == 0 then refuse("no-command-grammar") end

-- ── the remainder must be explanation, never another criterion ──────────────
local rest = (i <= n) and table.concat(words, " ", i, n) or ""
-- "…exits 0 with the arms above" / "with the five arms against …" names the
-- fixture's OWN arms, which the command already runs: explanation, not a new
-- criterion. "with every existing ok line unchanged" (1437-gbwi) is not.
-- The .sh's ERE: ^with (the |all )?([A-Za-z0-9-]+ )?arms?([^A-Za-z]|$)
local function arms_tail(x)
    return x == "arm" or x == "arms" or x:match("^arm[^A-Za-z]") ~= nil or x:match("^arms[^A-Za-z]") ~= nil
end
local function arms_re(r)
    local s = r:match("^with (.*)$")
    if not s then return false end
    for _, p in ipairs({ "the ", "all ", "" }) do
        if s:sub(1, #p) == p then
            local x = s:sub(#p + 1)
            if arms_tail(x) then return true end
            local y = x:match("^[A-Za-z0-9-]+ (.*)$")
            if y and arms_tail(y) then return true end
        end
    end
    return false
end
local explained = rest == "" or rest:match("^where") or rest:match("^Where") or rest:match("^PRE%-FIX")
    or rest:match("^pre%-fix") or rest:match("^Pre%-fix") or rest:sub(1, 1) == "("
if not explained and not arms_re(rest) then
    local f, c = {}, 0
    for w in rest:gmatch("[^ ]+") do c = c + 1; if c > 6 then break end; f[#f + 1] = w end
    refuse("uncovered-criterion:" .. table.concat(f, "_"))
end
for t = i, n do if words[t] == "AND" then refuse("uncovered-criterion:AND") end end

-- ── run and compare ─────────────────────────────────────────────────────────
local TIMEOUT_S = env.get("TILLANDSIAS_CLOSURE_TIMEOUT_S") or "1800"
if TIMEOUT_S == "" or TIMEOUT_S:find("%D") then TIMEOUT_S = "1800" end

-- expected token -> anchored Lua pattern; <placeholder> = any non-space run
local function to_pattern(e)
    local parts, pos = {}, 1
    while true do
        local a, b = e:find("<[A-Za-z0-9_-]*>", pos)
        local lit = e:sub(pos, (a or 0) - 1)
        if not a then lit = e:sub(pos) end
        parts[#parts + 1] = (lit:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
        if not a then break end
        parts[#parts + 1] = "%S+"
        pos = b + 1
    end
    return "^" .. table.concat(parts) .. "$"
end

local lines_out, worst, first_bad = {}, 0, nil
local function say(line, bad)
    lines_out[#lines_out + 1] = line
    if bad then worst = 1; first_bad = first_bad or #lines_out end
end
for idx, argv0 in ipairs(cmds) do
    local argv, envs = {}, {}
    local started = false
    for _, w in ipairs(argv0) do
        if not started and w:match("^[A-Z_][A-Z0-9_]*=") then
            local kname, v = w:match("^([^=]+)=(.*)$"); envs[kname] = v
        else started = true; argv[#argv + 1] = w end
    end
    -- A relative program path is the repo's own script, resolved from the run's cwd.
    if argv[1] and argv[1]:find("/") and not fixture.is_abs(argv[1]) then argv[1] = root .. "/" .. argv[1] end
    local r = proc.run({ argv = argv, cwd = root, env = envs, stdin = "", timeout_ms = tonumber(TIMEOUT_S) * 1000 })
    local outp = r.stdout or ""
    local rc = (r.status == "timed_out") and "timeout" or tostring(r.code)

    local expect, rc_want = expects[idx], rcs[idx]
    if expect ~= "" then
        local pat, hit = to_pattern(expect), nil
        for line in (outp .. "\n"):gmatch("([^\n]*)\n") do
            for f in line:gmatch("%S+") do if f:match(pat) then hit = f; break end end
            if hit then break end
        end
        if not hit then
            -- The closest measured token: same family (the segment after the first ':').
            local fam = expect:find(":", 1, true) and expect:match("^[^:]*:([^:]*)") or expect
            local measured
            for line in (outp .. "\n"):gmatch("([^\n]*)\n") do
                for f in line:gmatch("%S+") do
                    if f:match("^[^:]*:([^:]*)") == fam then measured = f; break end
                end
                if measured then break end
            end
            say("unmet:closure:" .. order .. ":expected=" .. expect .. " measured=" .. (measured or "none"), true)
        elseif rc ~= rc_want then
            say("unmet:closure:" .. order .. ":rc=" .. rc, true)
        else
            say("ok:closure:" .. order .. ":" .. hit, false)
        end
    else
        if rc ~= rc_want then
            say("unmet:closure:" .. order .. ":rc=" .. rc, true)
        else
            -- An rc-only criterion cannot tell a pass from a SKIP: fixtures exit 0
            -- on skip:<reason> (no plan binary, no jq, …) having exercised nothing.
            local last = ""
            for line in (outp .. "\n"):gmatch("([^\n]*)\n") do if line:find("%S") then last = line end end
            if last:match("^skip:") or last:match("^skipped:") then
                say("unmet:closure:" .. order .. ":skipped:" .. (last:match("^(%S*)") or last), true)
            else
                say("ok:closure:" .. order .. ":rc=" .. rc, false)
            end
        end
    end
end

-- The exit code rides the last line: an unmet run ends on its first unmet line.
local final = (worst == 1) and first_bad or #lines_out
for t, line in ipairs(lines_out) do if t ~= final then out.line(line) end end
verdict.emit(lines_out[final], worst)
