#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1577-g96z, order:1570-k5yt, order:1577-57u3, spec:ci-release
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH
--
-- test-carried-obligations.lua — scripts/lua/check-carried-obligations.lua on
-- CONSTRUCTED diffs in a scratch git repo (methodology carried_obligations,
-- 1570-k5yt). A Lua fixture on `tillandsias-plan script run`, not a .sh: the
-- guard's own change is DUE under the rule it implements, and a new shell
-- fixture would have added exactly the item its port removed — measured, the
-- guard said `due` on its own first draft for that reason.
--
-- Each arm is one of the guard's verdicts:
--   1 DUE        an edited scripts/check-x.sh with no port and no trailer prints
--                carried:shell-to-lua:due:<item> (<n> lines) and, on stderr, the
--                exact line `Carried-Waiver: shell-to-lua <reason>`; exit 0.
--   2 SILENT     the same change with --landing is refused (exit 1).
--   3 WAIVED     plus a `Carried-Waiver:` trailer: waived:<reason>, and landing
--                passes.
--   4 PAID       deleting a check-*.sh and adding its Lua port: paid:<path>.
--   5 SLACK      deleting a floor line for a file already gone is NOT paid.
--   6 NOT DUE    NEGATIVE CONTROL: a crates/-only change is not-due, exit 0,
--                never shown the obligation, even at landing.
--   7 OFFER      two refs one order apart are offered different items.
--   8 UNPARSED   a Carried-Waiver line NOT in the message's last paragraph (so
--                git does not parse it as a trailer) is named — "waiver present
--                but not a trailer" — and refused at landing as
--                violation:carried:shell-to-lua:waiver-not-a-trailer.
--   9 TAKEN      an open origin/work/* ref that deletes the smallest item makes
--                the guard skip it (`taken-by:work/<ref>` on stderr) and offer
--                another; two hosts ported the same offered item on 2026-10-10.
--   9b BLOCKED   (2470-jqnv) scripts/portability/shell-to-lua-blocked.txt names an
--                item and the order of the row that blocks its port. OPEN row: the
--                item is skipped (`blocked-by:<order>:<status>`) and another is
--                offered. CLOSED (implemented): offered again, `blocked-closed:`.
--                UNKNOWN order: nothing is hidden, `blocked-unknown:`. CONTROL: an
--                open row with no list line blocks nothing.
--  10 WRAPPER    a tiny exec shim is never offered as small: onto a population
--                script it is no item of its own; onto any other script it is
--                sized as the callee and named `wrapper-of:<callee>`.
--  11 WIDENED    porting a scripts/audit-*.sh (a backlog `population` glob
--                outside the ratchet's four prefixes) pays (1577-57u3).
--  12 WRAPPED    a wrapper counts once with its callee: porting the callee
--                alone does not pay; retiring both does.
--  13 COUNTER    the ok: line ends counter=shell-to-lua:<n>.
--  14 FIRED      --burndown over ten waived `Carried:` landings with a flat
--                counter prints trigger=fired; a not-due landing is not counted.
--  15 CLEAR      one paid landing that deletes an item clears the trigger.
--  16 STALE      (1589-hm2r) a work ref deleting the smallest item is pushed to the
--                REMOTE after the clone's last fetch: the pre-snapshot guard (from
--                git) offers it; the fixed guard fetches first and reports it
--                taken-by with snapshot=<iso>; offline it says snapshot=stale:<age>.
--  19-21 FORGE-HELPER-SHELL (2049-74tx) the second backlog: its counter
--                counts helper shell-outs, a port pays it, and an advisory due
--                change still lands.
--  RETIRED   (2219-crmv) deleting an uncounted top-level scripts/*.sh pays
--  RENAMED   (2219-crmv) renaming one pays nothing: silent at landing
--  17 PAID-BUT-TAKEN (1589-hm2r, measured by yoga) a port duplicating another
--                open work ref: pre-snapshot prints paid; the fixed guard refuses
--                refused:carried:paid-but-taken-by:work/<ref>:<item> on every push
--                and at landing; a conflict: waiver trailer clears it.
--  MODULE    (2524-mbnd) with a `module_table`, a change is offered only scripts of
--            the modules it touches, owes nothing when it touches none or when its
--            module has nothing small left, and retiring an offered script pays.
--  MODULE EDITED editing a listed script itself owes THAT script's port or a waiver,
--            outside the area and over the ceiling too; a KEEP-SHELL one owes nothing.
--  MODULE WAIVER a trailer on a commit that is not HEAD counts.
--
-- PRE-GUARD CODE FAILS IT: with no check-carried-obligations.lua the first arm
-- refuses the whole fixture, never a skip.
--
-- Usage: tillandsias-plan script run scripts/lua/test-carried-obligations.lua [-- --plan <bin>]
-- The plan binary (to run the guard) is --plan, TILLANDSIAS_PLAN_BIN, or
-- TILLANDSIAS_SCRIPT_RUNNER_BIN (exported by build.sh's _run_lua_decider).

local GUARD_REL = "scripts/lua/check-carried-obligations.lua"
if not fs.exists(GUARD_REL) then
    verdict.emit("violation:carried-obligations-fixture:no-guard", 1,
        "scripts/lua/check-carried-obligations.lua does not exist — no tool says what a change owes (1577-g96z)")
end

local PLAN
for i = 1, #arg do if arg[i] == "--plan" then PLAN = arg[i + 1] end end
if not PLAN or PLAN == "" then PLAN = require("common.fixture").plan_binary() end
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then
    verdict.could_not_run("carried-obligations-fixture", "no plan binary named (--plan, TILLANDSIAS_PLAN_BIN or TILLANDSIAS_SCRIPT_RUNNER_BIN)")
end

-- 2754-h4s3: every guard run asks a STUB gh for a ref's PR state, never the
-- real one (hermetic; it answers the state the arm wrote, and exits 1 — no
-- PR — when there is none). Set once the scratch repo exists (GH_STUB below).
local GH_STUB
local function run(argv, opts)
    local spec = { argv = argv, timeout_ms = 120000 }
    for k, v in pairs(opts or {}) do spec[k] = v end
    if GH_STUB and spec.env and spec.env.TILLANDSIAS_REPO_ROOT then spec.env.TILLANDSIAS_CARRIED_GH = GH_STUB end
    return proc.run(spec)
end
local top = run({ "git", "rev-parse", "--show-toplevel" })
local ROOT = text.trim(top.stdout or "")
local GUARD = ROOT .. "/" .. GUARD_REL

-- A per-run scratch dir under target/plan-scratch (never /tmp, never the
-- checkout proper), named from the clock so two runs do not collide.
local REL = "target/plan-scratch/carried-obligations-" .. time.iso_utc() .. "-" .. tostring(math.random(100000, 999999))
local R = ROOT .. "/" .. REL
local function write(rel, content) fs.write(REL .. "/" .. rel, content) end
local function G(args)
    local argv = { "git", "-c", "user.email=f@f", "-c", "user.name=f", "-c", "commit.gpgsign=false" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = run(argv, { cwd = R })
    if not (r.status == "exited" and r.code == 0) then
        verdict.could_not_run("carried-obligations-fixture", "git " .. table.concat(args, " ") .. " failed: " .. (r.stderr or ""))
    end
    return r
end

for _, d in ipairs({ "", "/methodology", "/scripts", "/scripts/portability", "/scripts/lua", "/crates" }) do fs.mkdir(REL .. d) end
write("methodology/convergence.yaml", table.concat({
    "carried_obligations:",
    "  window_size: 10",
    "  backlogs:",
    "    - name: shell-to-lua",
    "      stage: gentle",
    "      area:",
    "        - scripts/check-*.sh",
    "        - scripts/test-*.sh",
    "        - scripts/verify-*.sh",
    "        - scripts/guard-*.sh",
    "        - scripts/lua/**",
    "        - scripts/audit-*.sh",
    "        - scripts/gate-steps.d/**",
    "      population:",
    "        - scripts/check-*.sh",
    "        - scripts/test-*.sh",
    "        - scripts/verify-*.sh",
    "        - scripts/guard-*.sh",
    "        - scripts/audit-*.sh",
    "      population_excludes: scripts/portability/bootstrap-shell-allowlist.txt",
    "      item_ceiling_lines: 150", "" }, "\n"))
write("scripts/portability/bootstrap-shell-allowlist.txt", "# the shell that stays shell\n")
write("scripts/portability/shell-decider-floor.txt", "scripts/check-gone.sh\nscripts/check-x.sh\nscripts/check-y.sh\n")
local function n_lines(prefix, n) local t = {} for i = 1, n do t[i] = "echo " .. prefix .. i end return table.concat(t, "\n") .. "\n" end
write("scripts/check-x.sh", n_lines("x", 10))
write("scripts/check-y.sh", n_lines("y", 4))
write("scripts/check-w.sh", n_lines("w", 6))
write("scripts/test-z.sh", n_lines("z", 2))
-- Over the ceiling, so never offered, but counted (the widened population).
write("scripts/audit-x.sh", n_lines("a", 160))
write("crates/a.rs", "fn main() {}\n")
-- proc.run's command-policy audit writes .cache/metrics/ under a repo root
-- (1443-w9hf); gitignored in the real checkout, so ignored here too.
-- 2044-kx7e: the arms' own scratch (the bare remote, the late clone, the
-- pre-fix guard copies) lives inside this repo, so an arm's `git add -A`
-- swallowed it and the next `checkout base` deleted the remote from under the
-- arms after it. Ignored from the start.
write(".gitignore", ".cache/\n/remote.git/\n/late/\n/pre-*-guard.lua\n")
G({ "init", "-q", "-b", "base" })
G({ "add", "-A" }); G({ "commit", "-qm", "base" })
fs.mkdir(REL .. "/.cache")
-- The stub answers the guard's one GraphQL query: for the alias the query
-- gives work/9999-take it prints `<alias> <STATE>`; no state file = no PR
-- (`<alias> `, exit 0); gh-hang = a locked keyring (sleeps past the timeout).
fs.write(REL .. "/.cache/gh-stub", '#!/bin/sh\nd=$(dirname "$0")\n[ -f "$d/gh-hang" ] && exec sleep 60\na=$(printf "%s" "$*" | sed -n \'s/.*[{ ]\\(r[0-9]*\\):pullRequests(headRefName:"work\\/9999-take".*/\\1/p\')\n[ -n "$a" ] || exit 0\nprintf "%s %s\\n" "$a" "$(cat "$d/gh-state" 2>/dev/null)"\nexit 0\n')
proc.run({ argv = { "chmod", "+x", R .. "/.cache/gh-stub" }, timeout_ms = 10000 })
GH_STUB = R .. "/.cache/gh-stub"

local function change(ref) G({ "checkout", "-q", "base" }); G({ "checkout", "-q", "-B", ref, "base" }) end
local function judge(landing, base_ref, mode)
    local argv = { PLAN, "script", "run", GUARD }
    if landing then argv[#argv + 1] = "--"; argv[#argv + 1] = "--landing" end
    if mode then argv[#argv + 1] = "--"; argv[#argv + 1] = mode end
    local r = run(argv, { cwd = R, env = { TILLANDSIAS_REPO_ROOT = R, TILLANDSIAS_CARRIED_BASE = base_ref or "base" } })
    return (r.status == "exited" and r.code or -1), (r.stdout or ""), (r.stderr or "")
end
local function has_line(s, want) for _, l in ipairs(text.lines(s)) do if l == want then return true end end return false end
local function grep(s, re) for _, l in ipairs(text.lines(s)) do if text.is_match(l, re) then return l end end return nil end

local passed, failed = {}, {}
local function check(name, cond, why)
    if cond then passed[#passed + 1] = name; out.line("ok:   " .. name)
    else failed[#failed + 1] = name; out.line("FAIL: " .. name .. " — " .. why) end
end

-- 1 + 2. DUE, and SILENT at landing
change("work/1234-abcd")
write("scripts/check-x.sh", n_lines("x", 10) .. "echo edited\n")
G({ "commit", "-qam", "edit a shell decider" })
local rc, o, e = judge(false)
check("DUE: due:<item> (<n> lines) and the waiver line to paste; a work push exits 0",
    rc == 0 and grep(o, [[^carried:shell-to-lua:due:scripts/check-[a-z]+\.sh \([0-9]+ lines\)$]]) ~= nil
        and has_line(e, "Carried-Waiver: shell-to-lua <reason>"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
rc, o = judge(true)
check("SILENT: the due change with neither port nor trailer is refused at landing (exit 1)",
    rc == 1 and has_line(o, "violation:carried:shell-to-lua:silent"), "rc=" .. rc .. " out=[" .. o .. "]")

-- 3. WAIVED
G({ "commit", "-q", "--allow-empty", "-m", "carry nothing this time", "-m", "Carried-Waiver: shell-to-lua too-big:scripts/check-y.sh:200" })
rc, o = judge(true)
check("WAIVED: the trailer is read and printed, and landing passes",
    rc == 0 and has_line(o, "carried:shell-to-lua:waived:too-big:scripts/check-y.sh:200"), "rc=" .. rc .. " out=[" .. o .. "]")

-- 3b. (2720-4w7t) A FREE-TEXT reason is accepted at the same strength as a conventional
-- one: the same change waived each way lands with the same rc and the same verdict
-- shape. The preferred blocked-by form must never be the only way through, or a guard
-- pulls agents into naming a row that blocks nothing.
local function waived_with(ref, reason)
    change(ref)
    write("scripts/check-x.sh", n_lines("x", 10) .. "echo edited " .. ref .. "\n")
    G({ "commit", "-qam", "edit a shell decider" })
    G({ "commit", "-q", "--allow-empty", "-m", "waive", "-m", "Carried-Waiver: shell-to-lua " .. reason })
    return judge(true)
end
local FREE = "macOS pool exhausted; remaining items ported or allowlisted"
local rcf, of = waived_with("work/1239-free", FREE)
local rcb, ob = waived_with("work/1240-blkd", "blocked-by:9999-blkd")
check("WAIVED-FREE: a free-text reason lands exactly as blocked-by does (same rc, waived:<reason>)",
    rcf == 0 and rcb == 0 and has_line(of, "carried:shell-to-lua:waived:" .. FREE)
        and has_line(ob, "carried:shell-to-lua:waived:blocked-by:9999-blkd"),
    "free rc=" .. rcf .. " [" .. of .. "] / blocked-by rc=" .. rcb .. " [" .. ob .. "]")
-- 3c. The remedy never offers blocked-by without saying it must be true.
change("work/1241-hint")
write("scripts/check-x.sh", n_lines("x", 10) .. "echo edited hint\n")
G({ "commit", "-qam", "edit a shell decider" })
local _, _, eh = judge(false)
check("HINT: the remedy names blocked-by only with 'ONLY if that row really blocks this work' and offers free text",
    eh:find("ONLY if that row really blocks this work", 1, true) ~= nil and eh:find("free-text reason", 1, true) ~= nil,
    "err=[" .. eh:sub(1, 600) .. "]")

-- 4. PAID
change("work/1235-efgh")
G({ "rm", "-q", "scripts/check-y.sh" })
write("scripts/lua/check-y.lua", 'verdict.ok("y")\n')
write("scripts/portability/shell-decider-floor.txt", "scripts/check-gone.sh\nscripts/check-x.sh\n")
G({ "add", "-A" }); G({ "commit", "-qm", "port check-y to Lua" })
rc, o = judge(true)
check("PAID: deleting a check-*.sh and adding its Lua port prints paid:<that path>",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:scripts/check-y.sh"), "rc=" .. rc .. " out=[" .. o .. "]")

-- 5. SLACK
change("work/1236-ijkl")
write("scripts/portability/shell-decider-floor.txt", "scripts/check-x.sh\nscripts/check-y.sh\n")
G({ "commit", "-qam", "drop the floor line of a file already gone" })
rc, o = judge(true)
check("SLACK: removing a floor line for a file already gone is not paid (and not due)",
    rc == 0 and has_line(o, "carried:shell-to-lua:not-due") and not o:find(":paid:", 1, true), "rc=" .. rc .. " out=[" .. o .. "]")

-- 6. NOT DUE
change("work/1237-mnop")
write("crates/a.rs", 'fn main() { println!("x"); }\n')
G({ "commit", "-qam", "crates only" })
rc, o, e = judge(true)
check("NOT DUE: a crates/-only change prints not-due, is never shown the obligation, and exits 0 even at landing",
    rc == 0 and has_line(o, "carried:shell-to-lua:not-due") and not e:find("Carried-Waiver", 1, true),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")

-- 7. OFFER
change("work/1240-qrst")
write("scripts/check-w.sh", n_lines("w", 6) .. "echo e1\n"); G({ "commit", "-qam", "e1" })
local _, oa = judge(false)
change("work/1241-uvwx")
write("scripts/check-w.sh", n_lines("w", 6) .. "echo e2\n"); G({ "commit", "-qam", "e2" })
local _, ob = judge(false)
local a, b = oa:match("due:(%S+)"), ob:match("due:(%S+)")
check("OFFER: refs one order apart are offered different items",
    a ~= nil and b ~= nil and a ~= b, "1240 offered [" .. tostring(a) .. "], 1241 offered [" .. tostring(b) .. "]")

-- 8. UNPARSED waiver
change("work/1238-unpa")
write("scripts/check-x.sh", n_lines("x", 10) .. "echo u\n")
G({ "commit", "-qa", "-m", "edit with a misplaced waiver", "-m", "Carried-Waiver: shell-to-lua too-big:scripts/check-y.sh:200",
    "-m", "A closing paragraph after the waiver, so git does not read it as a trailer." })
rc, o, e = judge(true)
check("UNPARSED: a waiver outside the last paragraph is named and refused at landing as waiver-not-a-trailer",
    rc == 1 and has_line(o, "violation:carried:shell-to-lua:waiver-not-a-trailer")
        and e:find("waiver present but not a trailer: move it to the last paragraph", 1, true) ~= nil,
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")

-- 9. TAKEN: another open work ref deletes the smallest item (check-y.sh)
change("work/9999-take")
G({ "rm", "-q", "scripts/check-y.sh" }); G({ "commit", "-qm", "another host ports check-y" })
local take_sha = text.trim(G({ "rev-parse", "HEAD" }).stdout)
G({ "update-ref", "refs/remotes/origin/work/9999-take", take_sha })
change("work/1000-tkn0") -- order 1000: without the skip, check-y.sh (smallest) is offered
write("scripts/check-x.sh", n_lines("x", 10) .. "echo t\n")
G({ "commit", "-qam", "edit while check-y is taken" })
rc, o, e = judge(false)
local offered = o:match("due:(%S+)")
check("TAKEN: the item another open work ref deletes is skipped with taken-by on stderr, and another is offered",
    rc == 0 and offered ~= nil and offered ~= "scripts/check-y.sh"
        and e:find("taken-by:work/9999-take scripts/check-y.sh", 1, true) ~= nil
        and not e:find("    scripts/check-y.sh (", 1, true),
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")

-- 9c-9e. PR STATE (2754-h4s3): the same taking ref, judged by its PR's state
-- through the stub gh. CLOSED frees the item; an OPEN draft still takes it; no
-- PR at all (the stub exits 1, as gh does) keeps today's behaviour.
local function pr_state_is(st)
    if st then fs.write(REL .. "/.cache/gh-state", st .. "\n")
    else proc.run({ argv = { "rm", "-f", R .. "/.cache/gh-state" }, timeout_ms = 10000 }) end
end
pr_state_is("CLOSED")
rc, o, e = judge(false)
offered = o:match("due:(%S+)")
check("PR CLOSED: a ref whose PR is closed takes nothing; its item is offered and the skip is named (2754-h4s3)",
    rc == 0 and offered == "scripts/check-y.sh" and e:find("taken-by-skipped:work/9999-take:pr-closed", 1, true) ~= nil
        and not e:find("taken-by:work/9999-take scripts/check-y.sh", 1, true),
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
pr_state_is("OPEN")
rc, o, e = judge(false)
offered = o:match("due:(%S+)")
check("PR OPEN DRAFT: a ref whose PR is open (a draft included) still takes its item (2754-h4s3)",
    rc == 0 and offered ~= nil and offered ~= "scripts/check-y.sh"
        and e:find("taken-by:work/9999-take scripts/check-y.sh", 1, true) ~= nil,
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
pr_state_is(nil)
rc, o, e = judge(false)
offered = o:match("due:(%S+)")
check("PR NONE: a ref with no PR (absent from the list) keeps today's behaviour and takes it (2754-h4s3)",
    rc == 0 and offered ~= nil and offered ~= "scripts/check-y.sh"
        and e:find("taken-by:work/9999-take scripts/check-y.sh", 1, true) ~= nil
        and not e:find("taken-by-skipped", 1, true),
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
-- 9f. GH HANGS (a locked login keyring): the PR says CLOSED, but gh never
-- answers; the guard gives up at its 10 s limit, names the skip, and every
-- ref takes as before. Bounded: the run must end well before the stub's 60 s.
pr_state_is("CLOSED")
fs.write(REL .. "/.cache/gh-hang", "1\n")
local t0 = time.now_ms()
rc, o, e = judge(false)
local took = time.now_ms() - t0
proc.run({ argv = { "rm", "-f", R .. "/.cache/gh-hang" }, timeout_ms = 10000 })
pr_state_is(nil)
offered = o:match("due:(%S+)")
check("PR GH TIMEOUT: a hanging gh is cut off, named (taken-by-pr-state-unknown), and the ref still takes (2754-h4s3)",
    rc == 0 and offered ~= nil and offered ~= "scripts/check-y.sh"
        and e:find("taken-by-pr-state-unknown:gh-", 1, true) ~= nil
        and e:find("taken-by:work/9999-take scripts/check-y.sh", 1, true) ~= nil
        and took < 45000,
    "rc=" .. rc .. " took=" .. took .. "ms offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
G({ "update-ref", "-d", "refs/remotes/origin/work/9999-take" })

-- 9b. BLOCKED (2470-jqnv): an item an OPEN plan row blocks is skipped, and is
-- offered again once the row closes. The scratch repo carries a one-row plan the
-- plan binary answers `status` from, and the list names check-y.sh (the smallest,
-- which order 1000 is offered when nothing skips it).
local function judge_plan()
    local e = { TILLANDSIAS_REPO_ROOT = R, TILLANDSIAS_CARRIED_BASE = "base" }
    e.TILLANDSIAS_PLAN_BIN = PLAN
    local r = run({ PLAN, "script", "run", GUARD }, { cwd = R, env = e })
    return (r.status == "exited" and r.code or -1), (r.stdout or ""), (r.stderr or "")
end
local function blocked_change(ref, status, list, order)
    change(ref)
    fs.mkdir(REL .. "/plan")
    write("plan/index.yaml", "packets:\n  - packet_id: the-blocking-row\n    order: \"9001-aaaa\"\n    status: " .. status .. "\n    title: \"blocks check-y's port\"\n")
    if list then write("scripts/portability/shell-to-lua-blocked.txt", "# blocked items\nscripts/check-y.sh " .. (order or "9001-aaaa") .. "\n") end
    write("scripts/check-x.sh", n_lines("x", 10) .. "echo b\n")
    G({ "add", "-A" }); G({ "commit", "-qm", "edit while check-y is blocked (" .. status .. ")" })
end
blocked_change("work/1000-blk0", "ready", true)
rc, o, e = judge_plan()
offered = o:match("due:(%S+)")
check("BLOCKED OPEN: an item an open row blocks is skipped with blocked-by:<order>:<status>, and another is offered",
    rc == 0 and offered ~= nil and offered ~= "scripts/check-y.sh"
        and e:find("blocked-by:9001-aaaa:ready scripts/check-y.sh", 1, true) ~= nil
        and not e:find("    scripts/check-y.sh (", 1, true),
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
blocked_change("work/1000-blk1", "implemented", true)
rc, o, e = judge_plan()
offered = o:match("due:(%S+)")
check("BLOCKED CLOSED: once the row is implemented the item is offered again, and the closed block is named",
    rc == 0 and offered == "scripts/check-y.sh" and e:find("blocked-closed:9001-aaaa scripts/check-y.sh", 1, true) ~= nil,
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
blocked_change("work/1000-blk2", "ready", true, "9002-zzzz")
rc, o, e = judge_plan()
offered = o:match("due:(%S+)")
check("BLOCKED UNKNOWN: a listed order the plan cannot answer hides nothing: the item is offered and blocked-unknown is named",
    rc == 0 and offered == "scripts/check-y.sh" and e:find("blocked-unknown:9002-zzzz scripts/check-y.sh", 1, true) ~= nil,
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")
blocked_change("work/1000-blk3", "ready", false)
rc, o, e = judge_plan()
offered = o:match("due:(%S+)")
check("BLOCKED CONTROL: an open row with NO list line blocks nothing: the smallest item is offered first",
    rc == 0 and offered == "scripts/check-y.sh" and not e:find("  blocked-by:9001", 1, true) and not e:find("  blocked-unknown:", 1, true) and not e:find("  blocked-closed:", 1, true),
    "rc=" .. rc .. " offered=[" .. tostring(offered) .. "] err=[" .. e .. "]")

-- 10. WRAPPER: a tiny exec shim is never offered as small. Onto a POPULATION
-- script (check-big.sh) it is not an item of its own (counted with its callee,
-- arm 12). Onto a script OUTSIDE the population (tool-big.sh) it is that
-- script's only representative, stays counted, is sized as its callee and is
-- named wrapper-of.
change("work/1001-wrap")
write("scripts/check-big.sh", n_lines("b", 200))
write("scripts/check-shim.sh", '#!/usr/bin/env bash\nexec "$(dirname "$0")/check-big.sh" "$@"\n')
write("scripts/tool-big.sh", n_lines("t", 200))
write("scripts/check-tshim.sh", '#!/usr/bin/env bash\nexec "$(dirname "$0")/tool-big.sh" "$@"\n')
write("scripts/check-x.sh", n_lines("x", 10) .. "echo w\n")
G({ "add", "-A" }); G({ "commit", "-qm", "two shims, two big scripts, and an edit" })
rc, o, e = judge(false)
check("WRAPPER: neither exec shim is offered as small; the one onto a non-population script is named wrapper-of",
    rc == 0 and not o:find("shim.sh", 1, true) and not e:find("    scripts/check-shim.sh (", 1, true)
        and not e:find("    scripts/check-tshim.sh (", 1, true)
        and e:find("wrapper-of:scripts/tool-big.sh scripts/check-tshim.sh", 1, true) ~= nil,
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")

-- 11. WIDENED: a decider outside the four ratchet prefixes is counted, so its
-- port pays (1577-57u3; 1570-25iq needed an uncounted-item waiver for this).
change("work/1011-wide")
G({ "rm", "-q", "scripts/audit-x.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/audit-x.lua", 'verdict.ok("audit-x")\n')
G({ "add", "-A" }); G({ "commit", "-qm", "port audit-x to Lua" })
rc, o = judge(true)
check("WIDENED: porting scripts/audit-x.sh (a population glob outside check-/test-/verify-/guard-) prints paid",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:scripts/audit-x.sh"), "rc=" .. rc .. " out=[" .. o .. "]")

-- 12. WRAPPED: a wrapper counts ONCE with its callee. With work/1001-wrap
-- (shim + big) as the base, porting big alone leaves the shim counted in its
-- place and does not pay; porting both does.
G({ "checkout", "-q", "work/1001-wrap" }); G({ "checkout", "-q", "-B", "work/1012-wrpd" })
G({ "rm", "-q", "scripts/check-big.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/check-big.lua", 'verdict.ok("big")\n')
G({ "add", "-A" }); G({ "commit", "-qm", "port the callee only" })
local rc_a, o_a = judge(true, "work/1001-wrap")
G({ "rm", "-q", "scripts/check-shim.sh" }); G({ "commit", "-qm", "and retire the shim" })
local rc_b, o_b = judge(true, "work/1001-wrap")
check("WRAPPED: porting a wrapped callee alone does not pay (the shim counts in its place); retiring both does",
    rc_a == 1 and has_line(o_a, "violation:carried:shell-to-lua:silent")
        and rc_b == 0 and has_line(o_b, "carried:shell-to-lua:paid:scripts/check-big.sh"),
    "callee-only rc=" .. rc_a .. " out=[" .. o_a .. "]; both rc=" .. rc_b .. " out=[" .. o_b .. "]")

-- 13. COUNTER: the ok: line carries the backlog's counter at HEAD.
-- base: check-x, check-y, check-w, test-z, audit-x = 5 (check-gone is only a
-- floor line).
change("work/1013-cntr")
write("crates/a.rs", 'fn main() { println!("c"); }\n')
G({ "commit", "-qam", "crates only" })
rc, o = judge(false)
check("COUNTER: the ok: line ends counter=shell-to-lua:5 (the population at HEAD)",
    rc == 0 and grep(o, [[^ok:carried-obligations:.* counter=shell-to-lua:5$]]) ~= nil, "rc=" .. rc .. " out=[" .. o .. "]")

-- 14 + 15. BURNDOWN: land commits trailered `Carried:` on a first-parent
-- history. Ten waived with a flat counter fire the stall trigger; a not-due
-- landing inside the window is not counted. One paid landing that really
-- deletes an item among the ten clears it.
local function landing(msg, trailer) G({ "commit", "-q", "--allow-empty", "-m", msg, "-m", "Carried: " .. trailer }) end
G({ "checkout", "-q", "base" }); G({ "checkout", "-q", "-B", "trunk-fired" })
landing("land(0): an older one", "shell-to-lua paid scripts/check-older.sh")
for i = 1, 5 do landing("land(" .. i .. ")", "shell-to-lua waived no-item-in-reach") end
landing("land(n): crates only", "shell-to-lua not-due")
for i = 6, 10 do landing("land(" .. i .. ")", "shell-to-lua waived no-item-in-reach") end
rc, o, e = judge(false, "trunk-fired", "--burndown")
check("FIRED: ten waived due landings and a flat counter print trigger=fired (the not-due landing is not counted)",
    rc == 0 and has_line(o, "burndown:shell-to-lua:count=5:stage=gentle:window=10:paid=0:waived=10:silent=0:trigger=fired")
        and has_line(o, "ok:carried-burndown:backlogs=1 fired=1"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
G({ "checkout", "-q", "base" }); G({ "checkout", "-q", "-B", "trunk-clear" })
for i = 1, 9 do landing("land(" .. i .. ")", "shell-to-lua waived no-item-in-reach") end
G({ "rm", "-q", "scripts/check-w.sh" })
G({ "commit", "-q", "-m", "land(10): port check-w", "-m", "Carried: shell-to-lua paid scripts/check-w.sh" })
rc, o = judge(false, "trunk-clear", "--burndown")
check("CLEAR: with one paid landing that deletes an item, the counter descends and trigger=clear",
    rc == 0 and has_line(o, "burndown:shell-to-lua:count=4:stage=gentle:window=10:paid=1:waived=9:silent=0:trigger=clear"),
    "rc=" .. rc .. " out=[" .. o .. "]")


-- 16. STALE SNAPSHOT (1589-hm2r): a work ref deleting the smallest item is
-- pushed to the REMOTE after this clone's last fetch. The pre-snapshot guard
-- (this guard as of its last committed version without `snapshot=`, from
-- git) judges the stale local refs and offers that item; the fixed guard
-- fetches the work refs first and reports it taken-by, stamped with its
-- snapshot. Both run here, on the same tree. Measured shape: work/1585-hb8w
-- was created at 06:33:30Z, yoga had fetched at 06:33:23Z, the guard ran at
-- 06:45 and two hosts ported check-litmus-yaml-parses.sh.
local BARE = R .. "/remote.git"
run({ "git", "init", "-q", "--bare", BARE })
G({ "checkout", "-q", "base" })
G({ "remote", "add", "origin", BARE })
G({ "push", "-q", "origin", "base" })
G({ "fetch", "-q", "origin" }) -- the clone's last fetch: no work refs yet
local LATE = R .. "/late"
run({ "git", "clone", "-q", "-b", "base", BARE, LATE })
local function GL(args)
    local argv = { "git", "-c", "user.email=f@f", "-c", "user.name=f", "-c", "commit.gpgsign=false" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return run(argv, { cwd = LATE })
end
GL({ "checkout", "-q", "-b", "work/9997-late" })
GL({ "rm", "-q", "scripts/check-y.sh" }); GL({ "commit", "-qm", "another host ports check-y after our fetch" })
GL({ "push", "-q", "origin", "work/9997-late" })
change("work/1000-late") -- order 1000: check-y.sh (smallest) is the offer unless it is seen as taken
write("scripts/check-x.sh", n_lines("x", 10) .. "echo late\n")
G({ "commit", "-qam", "edit after another host's push we have not fetched" })

-- The pre-snapshot guard, from the real checkout's history.
local PRE
local hist = run({ "git", "log", "--format=%H", "--", GUARD_REL }, { cwd = ROOT })
for _, sha in ipairs(text.lines(hist.stdout or "")) do
    if sha ~= "" then
        local s = run({ "git", "show", sha .. ":" .. GUARD_REL }, { cwd = ROOT })
        if s.status == "exited" and s.code == 0 and not text.contains(s.stdout or "", "snapshot=") then
            fs.write(REL .. "/pre-snapshot-guard.lua", s.stdout)
            PRE = R .. "/pre-snapshot-guard.lua"
            break
        end
    end
end
local function judge_with(guard)
    local r = run({ PLAN, "script", "run", guard }, { cwd = R, env = { TILLANDSIAS_REPO_ROOT = R, TILLANDSIAS_CARRIED_BASE = "base" } })
    return (r.status == "exited" and r.code or -1), (r.stdout or ""), (r.stderr or "")
end
if PRE then
    local _, po = judge_with(PRE)
    local pre_offer = po:match("due:(%S+)")
    check("STALE (control): the pre-snapshot guard, on the clone's stale refs, offers the item another host already took",
        pre_offer == "scripts/check-y.sh", "pre-snapshot offered [" .. tostring(pre_offer) .. "]")
else
    check("STALE (control): the pre-snapshot guard is in this clone's history", false, "no committed guard without snapshot=")
end
rc, o, e = judge_with(GUARD)
local fixed_offer = o:match("due:(%S+)")
local taken_line = grep(e, [[taken-by:work/9997-late scripts/check-y\.sh snapshot=\d{4}-\d\d-\d\dT]])
check("STALE: the fixed guard fetches first, reports the item taken-by with its snapshot, and offers another",
    rc == 0 and fixed_offer ~= nil and fixed_offer ~= "scripts/check-y.sh" and taken_line ~= nil,
    "rc=" .. rc .. " offered=[" .. tostring(fixed_offer) .. "] err=[" .. e .. "]")
-- Offline: no fetch, and the line says the snapshot is stale and how old.
local r_off = run({ PLAN, "script", "run", GUARD }, { cwd = R, env = { TILLANDSIAS_REPO_ROOT = R,
    TILLANDSIAS_CARRIED_BASE = "base", TILLANDSIAS_CARRIED_NO_FETCH = "1" } })
check("STALE (offline): with no fetch the offer lines say snapshot=stale:<age>",
    grep(r_off.stderr or "", [[snapshot=stale:(\d+h\d\dm|unknown)]]) ~= nil, "err=[" .. (r_off.stderr or "") .. "]")

-- 16b. DIVERGED (1607-8bq5): the mirror marks work/9997-late diverged
-- (refs/tillandsias/diverged/work/9997-late, 1606-25nf). The fixed guard does
-- NOT count it as taking check-y.sh: it prints taken-by-unknown and still
-- offers check-y.sh. The guard with its BEGIN/END-1607 blocks stripped (the
-- pre-fix shape) reports it taken-by, in the same run. Arm 9 is the negative
-- control: an unmarked ref is still taken-by.
local fixed_src = fs.read(GUARD_REL) or ""
local pre1607 = fixed_src
for _, tag in ipairs({ "1607%-FETCH", "1607%-DIVERGED", "1607%-SKIP", "1607%-SKIP%-END" }) do
    pre1607 = pre1607:gsub("%s*%-%- BEGIN%-" .. tag .. "\n.-%-%- END%-" .. tag .. "\n", "\n")
end
fs.write(REL .. "/pre-1607-guard.lua", pre1607)
local late_tip = text.trim(run({ "git", "-C", BARE, "rev-parse", "refs/heads/work/9997-late" }).stdout or "")
run({ "git", "-C", BARE, "update-ref", "refs/tillandsias/diverged/work/9997-late", late_tip })
local _, po7, pe7 = judge_with(R .. "/pre-1607-guard.lua")
rc, o, e = judge_with(GUARD)
check("DIVERGED (control): the pre-1607 guard counts the mirror-diverged ref as taking check-y.sh",
    pre1607 ~= fixed_src and pe7:find("taken-by:work/9997-late scripts/check-y.sh", 1, true) ~= nil and po7:match("due:(%S+)") ~= "scripts/check-y.sh",
    "pre err=[" .. pe7 .. "]")
check("DIVERGED: a ref the mirror marks diverged prints taken-by-unknown and does not take its item",
    rc == 0 and e:find("taken-by-unknown:work/9997-late:diverged", 1, true) ~= nil
        and not e:find("taken-by:work/9997-late", 1, true) and o:match("due:(%S+)") == "scripts/check-y.sh",
    "rc=" .. rc .. " offered=[" .. tostring(o:match("due:(%S+)")) .. "] err=[" .. e .. "]")
run({ "git", "-C", BARE, "update-ref", "-d", "refs/tillandsias/diverged/work/9997-late" })

-- 17. PAID BUT TAKEN (1589-hm2r, measured by yoga): taken-by filtered only the
-- OFFER list, so a change porting an item another open work ref already
-- deletes read as paid. Another host pushes work/9996-dup deleting check-w.sh
-- AFTER our fetch; our change ports the same item. The pre-snapshot guard
-- prints paid:scripts/check-w.sh; the fixed guard refreshes, sees the other
-- ref, and prints refused:carried:paid-but-taken-by:work/9996-dup:scripts/check-w.sh
-- (and refuses it at landing).
GL({ "checkout", "-q", "base" }); GL({ "checkout", "-q", "-b", "work/9996-dup" })
GL({ "rm", "-q", "scripts/check-w.sh" }); GL({ "commit", "-qm", "another host ports check-w" })
GL({ "push", "-q", "origin", "work/9996-dup" })
change("work/1002-dup")
G({ "rm", "-q", "scripts/check-w.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/check-w.lua", "verdict.emit('ok:w', 0)\n")
G({ "add", "-A" }); G({ "commit", "-qm", "our port of check-w, duplicating 9996-dup" })
if PRE then
    local _, po = judge_with(PRE)
    check("PAID-BUT-TAKEN (control): the pre-snapshot guard reads the duplicate port as paid",
        has_line(po, "carried:shell-to-lua:paid:scripts/check-w.sh"), "pre-snapshot out=[" .. po .. "]")
end
rc, o, e = judge_with(GUARD)
check("PAID-BUT-TAKEN: the fixed guard refreshes and refuses the duplicate port, naming the other ref",
    rc == 1 and has_line(o, "refused:carried:paid-but-taken-by:work/9996-dup:scripts/check-w.sh"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
local rl = run({ PLAN, "script", "run", GUARD, "--", "--landing" }, { cwd = R, env = { TILLANDSIAS_REPO_ROOT = R, TILLANDSIAS_CARRIED_BASE = "base" } })
check("PAID-BUT-TAKEN at landing: refused, exit 1",
    rl.status == "exited" and rl.code == 1 and text.contains(rl.stdout or "", "paid-but-taken-by:work/9996-dup:scripts/check-w.sh"),
    "rc=" .. tostring(rl.code) .. " out=[" .. (rl.stdout or "") .. "]")
-- The remedy, COPIED (2152-t5p9): land-queue's eviction hint is the guard's first
-- column-0 `Carried-Waiver:` line. It must name the BACKLOG, and pasting it
-- verbatim as a trailer must be admitted. Before 2152-t5p9 there was no such line,
-- and the queue told people to write `Carried-Waiver: paid-but-taken-by ...`.
local hint = nil
for l in (rl.stderr or ""):gmatch("[^\n]+") do
    if l:match("^Carried%-Waiver: ") then hint = l; break end
end
check("PAID-BUT-TAKEN hint: the guard prints a column-0 waiver line keyed by the backlog",
    hint ~= nil and text.starts_with(hint, "Carried-Waiver: shell-to-lua conflict:scripts/check-w.sh"),
    "hint=[" .. tostring(hint) .. "] err=[" .. (rl.stderr or "") .. "]")
G({ "commit", "-q", "--allow-empty", "-m", "duplicate of 9996-dup", "-m", hint or "Carried-Waiver: paid-but-taken-by <reason>" })
rc, o, e = judge_with(GUARD)
check("PAID-BUT-TAKEN remedy: the copied hint, pasted verbatim as a trailer, is admitted (waived, exit 0)",
    rc == 0 and has_line(o, "carried:shell-to-lua:waived:conflict:scripts/check-w.sh (#<pr>)"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")

-- 18. STACKED (2044-kx7e, measured: #1002 evicted 2026-11-08). A change ports
-- check-x.sh and pushes its ref; a second work ref is STACKED ON it (contains
-- it, adds one unrelated commit) and is pushed too. The stacked ref deletes
-- check-x.sh only because it inherits our deletion, so it must not "take" our
-- payment. The pre-fix guard listed every deletion since merge-base(BASE,
-- ref) and refused paid-but-taken-by the stacked ref. Arm 17 is the control:
-- an INDEPENDENT ref deleting the same item is still refused.
change("work/1004-own")
G({ "rm", "-q", "scripts/check-x.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/check-x.lua", "verdict.emit('ok:x', 0)\n")
G({ "add", "-A" }); G({ "commit", "-qm", "our port of check-x" })
G({ "push", "-q", "origin", "work/1004-own" })
G({ "checkout", "-q", "-b", "work/1005-stack" })
write("crates/b.rs", "fn b() {}\n")
G({ "add", "-A" }); G({ "commit", "-qm", "unrelated work stacked on 1004-own" })
G({ "push", "-q", "origin", "work/1005-stack" })
G({ "checkout", "-q", "work/1004-own" })
rc, o, e = judge_with(GUARD)
check("STACKED: a work ref stacked ON the change does not take the change's own paid item",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:scripts/check-x.sh")
        and not text.contains(o, "paid-but-taken-by:work/1005-stack"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")

-- 18b. STACKED AFTER A TRUNK MERGE (2122-hv95, measured: #1149/#1150/#1152
-- evicted 2026-11-19 by #1156, stacked on #1149). Both the change and the ref
-- stacked on it later merge a NEWER trunk commit, so merge-base --all(HEAD,
-- stack) is {our port, the trunk commit}, and git picks the trunk one: the
-- 2044-kx7e diff from it shows our own inherited deletion as the stacked ref's.
-- The same payment is one payment when the deleting commit is already in HEAD.
local base_before = text.trim(G({ "rev-parse", "base" }).stdout or "")
-- Arm 18's refs also delete check-x.sh, independently of this arm: gone first,
-- so a refusal here can only name this arm's stacked ref.
G({ "push", "-q", "origin", "--delete", "work/1004-own", "work/1005-stack" })
G({ "fetch", "-q", "--prune", "origin" })
change("work/1006-own")
G({ "rm", "-q", "scripts/check-x.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/check-x.lua", "verdict.emit('ok:x', 0)\n")
G({ "add", "-A" }); G({ "commit", "-qm", "our port of check-x (18b)" })
G({ "push", "-q", "origin", "work/1006-own" })
G({ "checkout", "-q", "-b", "work/1007-stack" })
write("crates/s.rs", "fn s() {}\n")
G({ "add", "-A" }); G({ "commit", "-qm", "work stacked on 1006-own" })
G({ "checkout", "-q", "base" })
write("crates/t.rs", "fn t() {}\n")
G({ "add", "-A" }); G({ "commit", "-qm", "a newer trunk commit" })
G({ "checkout", "-q", "work/1007-stack" }); G({ "merge", "-q", "--no-edit", "base" })
G({ "push", "-q", "origin", "work/1007-stack" })
G({ "checkout", "-q", "work/1006-own" }); G({ "merge", "-q", "--no-edit", "base" })
local bases = G({ "merge-base", "--all", "HEAD", "work/1007-stack" }).stdout or ""
check("STACKED-AFTER-MERGE premise: the change and the stacked ref have two merge bases",
    #text.lines(text.trim(bases)) == 2, "merge-base --all=[" .. bases .. "]")
rc, o, e = judge_with(GUARD)
check("STACKED-AFTER-MERGE: a ref stacked on the change, both merged with newer trunk, does not take the change's own paid item",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:scripts/check-x.sh")
        and not text.contains(o, "paid-but-taken-by:work/1007-stack"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
G({ "push", "-q", "origin", "--delete", "work/1006-own", "work/1007-stack" })

-- 18c. SECOND ITEM TAKEN (2240-bkdb, measured: #1379 deleted three .sh files,
-- the first free, and printed paid while a later one duplicated #1376). The
-- guard judged only the FIRST removed item. Another ref deletes test-z.sh; our
-- change ports check-x.sh (free, first in population order) AND test-z.sh.
GL({ "checkout", "-q", "base" }); GL({ "checkout", "-q", "-b", "work/9995-scnd" })
GL({ "rm", "-q", "scripts/test-z.sh" }); GL({ "commit", "-qm", "another host ports test-z" })
GL({ "push", "-q", "origin", "work/9995-scnd" })
change("work/1010-two")
G({ "rm", "-q", "scripts/check-x.sh", "scripts/test-z.sh" })
fs.mkdir(REL .. "/scripts/lua")
write("scripts/lua/check-x.lua", "verdict.emit('ok:x', 0)\n")
write("scripts/lua/test-z.lua", "verdict.emit('ok:z', 0)\n")
G({ "add", "-A" }); G({ "commit", "-qm", "port check-x and test-z; test-z duplicates 9995-scnd" })
rc, o, e = judge_with(GUARD)
local hint2 = nil
for l in (e or ""):gmatch("[^\n]+") do if l:match("^Carried%-Waiver: ") then hint2 = l; break end end
check("SECOND-TAKEN: a change whose SECOND removed item another open ref deletes is refused, naming that item",
    rc == 1 and has_line(o, "refused:carried:paid-but-taken-by:work/9995-scnd:scripts/test-z.sh")
        and hint2 ~= nil and text.starts_with(hint2, "Carried-Waiver: shell-to-lua conflict:scripts/test-z.sh"),
    "rc=" .. rc .. " out=[" .. o .. "] hint=[" .. tostring(hint2) .. "]")
-- 18d. ONE QUERY (2911-fmid: 72 s on yoga over 807 work refs, a git process or two
-- for each). A git in front of the real one logs every call; told to, it refuses
-- --no-merged, as a git that cannot answer does. The state is 18c's: refused.
local TOOK = "refused:carried:paid-but-taken-by:work/9995-scnd:scripts/test-z.sh"
local real_git = require("common.fixture").which("git")
fs.mkdir(REL .. "/.cache/shim")
fs.write(REL .. "/.cache/shim/git", '#!/bin/sh\nd=$(dirname "$0")\necho "$*" >> "$d/log"\n'
    .. 'if [ -f "$d/refuse" ]; then case "$*" in *--no-merged*) exit 129;; esac; fi\nexec "' .. tostring(real_git) .. '" "$@"\n')
proc.run({ argv = { "chmod", "+x", R .. "/.cache/shim/git" }, timeout_ms = 10000 })
local function judge_shimmed()
    fs.write(REL .. "/.cache/shim/log", "")
    local r = run({ PLAN, "script", "run", GUARD }, { cwd = R, env = { TILLANDSIAS_REPO_ROOT = R, TILLANDSIAS_CARRIED_BASE = "base",
        PATH = R .. "/.cache/shim:" .. (env.get("PATH") or "/usr/bin:/bin") } })
    return r.stdout or "", fs.read(REL .. "/.cache/shim/log")
end
local so, slog = judge_shimmed()
check("ONE QUERY: the refs are asked about in one call, with no merge-base test per ref, and the verdict stands",
    has_line(so, TOOK) and text.contains(slog, "--no-merged=base") and not text.contains(slog, "--is-ancestor"),
    "out=[" .. so .. "] git calls=[" .. slog .. "]")
fs.write(REL .. "/.cache/shim/refuse", "")
so, slog = judge_shimmed()
check("ONE QUERY (fallback): when git refuses the query each ref is asked, and the taken item is still refused",
    has_line(so, TOOK) and text.contains(slog, "--is-ancestor"), "out=[" .. so .. "] git calls=[" .. slog .. "]")
-- The ref has landed in BASE and our change is behind it: BASE holds the
-- deletion, so no OPEN ref takes the item.
local base_was = text.trim(G({ "rev-parse", "base" }).stdout or "")
G({ "checkout", "-q", "base" }); G({ "merge", "-q", "--no-edit", "origin/work/9995-scnd" }); G({ "checkout", "-q", "work/1010-two" })
rc, o, e = judge_with(GUARD)
check("ONE QUERY: a ref BASE already contains takes nothing, though our change is behind it",
    not text.contains(o .. e, "taken-by:work/9995-scnd"), "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
G({ "branch", "-q", "-f", "base", base_was })

GL({ "push", "-q", "origin", "--delete", "work/9995-scnd" })
rc, o, e = judge_with(GUARD)
check("SECOND-TAKEN (control): with neither removed item taken, the same change is paid",
    rc == 0 and grep(o, [[^carried:shell-to-lua:paid:scripts/(check-x|test-z)\.sh$]]) ~= nil and not text.contains(o, "paid-but-taken-by"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
-- AMENDED (2911-fmid): our pushed ref holds the commit we have since amended, so
-- it has a deletion HEAD lacks. It is ours by name, and takes nothing from us.
G({ "push", "-q", "origin", "work/1010-two" }); G({ "commit", "-q", "--amend", "-m", "the same port, amended after the push" })
rc, o, e = judge_with(GUARD)
check("AMENDED: our own pushed ref, rewritten since, does not take the item we pay",
    rc == 0 and grep(o, [[^carried:shell-to-lua:paid:]]) ~= nil and not text.contains(o .. e, "taken-by:work/1010-two"),
    "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
G({ "checkout", "-q", "base" }); G({ "reset", "-q", "--hard", base_before })
G({ "checkout", "-q", "base" })
G({ "remote", "remove", "origin" })

-- 19-21. FORGE-HELPER-SHELL (2049-74tx, openspec forge-lua-helpers D4): a
-- second backlog counted by the same guard. Items are the external commands at
-- command positions in images/default/lib-*.sh; a comment and an `echo grep`
-- argument are not items.
-- RETIRED / RENAMED (2219-crmv): deleting a top-level scripts/*.sh OUTSIDE
-- the population (a wrapper or tombstone) pays; a rename does not.
G({ "checkout", "-q", "base" }); G({ "checkout", "-q", "-B", "retirebase", "base" })
write("scripts/tool-old.sh", "#!/usr/bin/env bash\necho retired >&2\nexit 0\n")
G({ "add", "-A" }); G({ "commit", "-qm", "an uncounted script" })
G({ "checkout", "-q", "-B", "work/1008-rtrd", "retirebase" })
G({ "rm", "-q", "scripts/tool-old.sh" })
write("scripts/check-x.sh", n_lines("x", 10) .. "echo r\n") -- its caller, in the area: the change is due
G({ "add", "-A" }); G({ "commit", "-qm", "retire an uncounted script" })
rc, o = judge(true, "retirebase")
check("RETIRED: deleting an uncounted scripts/*.sh pays at landing with no waiver (2219-crmv)",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:retired-uncounted:scripts/tool-old.sh"),
    "rc=" .. rc .. " out=[" .. o .. "]")
G({ "checkout", "-q", "-B", "work/1009-rnmd", "retirebase" })
G({ "mv", "scripts/tool-old.sh", "scripts/tool-new.sh" })
write("scripts/check-x.sh", n_lines("x", 10) .. "echo r\n")
G({ "add", "-A" }); G({ "commit", "-qm", "rename an uncounted script" })
rc, o = judge(true, "retirebase")
check("RENAMED: a rename of an uncounted scripts/*.sh pays nothing and is refused at landing as silent",
    rc == 1 and has_line(o, "violation:carried:shell-to-lua:silent") and not o:find(":paid:", 1, true),
    "rc=" .. rc .. " out=[" .. o .. "]")

G({ "checkout", "-q", "base" }); G({ "checkout", "-q", "-B", "helperbase", "base" })
fs.mkdir(REL .. "/images"); fs.mkdir(REL .. "/images/default")
write("methodology/convergence.yaml", fs.read(REL .. "/methodology/convergence.yaml") .. table.concat({
    "    - name: forge-helper-shell",
    "      stage: advisory",
    "      area:",
    "        - images/default/lib-*.sh",
    "      population:",
    "        - images/default/lib-*.sh", "" }, "\n"))
write("images/default/lib-a.sh", "v=$(sed -n p f | tr a b)\ngit log -1\n# grep in a comment\necho grep\n")
G({ "add", "-A" }); G({ "commit", "-qm", "helper base" })
rc, o = judge(false, "helperbase")
check("HELPER COUNTER: three shell-outs (sed, tr, git) count; a comment and an echo argument do not",
    rc == 0 and text.contains(o, "forge-helper-shell:3") and has_line(o, "carried:forge-helper-shell:not-due"),
    "rc=" .. rc .. " out=[" .. o .. "]")
G({ "checkout", "-q", "-B", "work/1006-hlpr", "helperbase" })
write("images/default/lib-a.sh", "v=$(tillandsias-plan script run --helper lua/a.lua)\ngit log -1\n# grep in a comment\necho grep\n")
G({ "commit", "-qam", "port the sed|tr pipe of lib-a to Lua" })
rc, o = judge(true, "helperbase")
check("HELPER PAID: removing a helper's sed|tr pipe pays forge-helper-shell and lowers its counter",
    rc == 0 and grep(o, [[^carried:forge-helper-shell:paid:images/default/lib-a\.sh:(sed|tr):1$]]) ~= nil
        and text.contains(o, "forge-helper-shell:1"),
    "rc=" .. rc .. " out=[" .. o .. "]")
G({ "checkout", "-q", "-B", "work/1007-hlpd", "helperbase" })
write("images/default/lib-a.sh", "v=$(sed -n p f | tr a b)\ngit log -1 | cut -c1-7\n")
G({ "commit", "-qam", "a helper edit that adds a cut" })
rc, o = judge(true, "helperbase")
check("HELPER ADVISORY: a helper edit that pays nothing is due but, advisory, still lands (exit 0)",
    rc == 0 and grep(o, [[^carried:forge-helper-shell:due:]]) ~= nil and not text.contains(o, "violation:"),
    "rc=" .. rc .. " out=[" .. o .. "]")
-- 2748-zf5g: a command after a reserved word is still a fork. Before the fix
-- every line below read as zero (the segment's first word was the keyword),
-- so `if ! grep` hid a grep and a port that moved a fork behind one booked a
-- drain that never happened. Eight forks, one per form, plus an echo argument
-- that must stay uncounted: 3 (lib-a) + 8 = 11.
G({ "checkout", "-q", "-B", "work/1010-rsvd", "helperbase" })
write("images/default/lib-b.sh", table.concat({
    "if ! grep -q x <<<\"$y\"; then cat f; fi",
    "elif tail -n1 f; then :",
    "while sort f; do cut -f1 f; done",
    "until uniq f; do :; done",
    "else wc -l f",
    "time head -1 f",
    "if echo grep; then :; fi", "" }, "\n"))
G({ "add", "-A" }); G({ "commit", "-qm", "helper forks behind reserved words" })
rc, o = judge(false, "work/1010-rsvd")
check("HELPER RESERVED: a fork after if/!/elif/while/until/then/do/else/time counts (8), an echo argument does not (2748-zf5g)",
    rc == 0 and text.contains(o, "forge-helper-shell:11"),
    "rc=" .. rc .. " out=[" .. o .. "]")
G({ "checkout", "-q", "base" })

-- 2524-mbnd. A base whose backlog names a module table: module A holds check-x
-- and the uncounted tool-a, module B the smaller check-y, module C one script
-- over the ceiling. check-w and test-z are in no module.
G({ "checkout", "-q", "-B", "modbase", "base" })
local conv = fs.read(REL .. "/methodology/convergence.yaml"):gsub("\r", "") -- autocrlf checkout
write("methodology/convergence.yaml", (conv:gsub("    %- name: shell%-to%-lua\n", "%0      module_table: plan/modules.md\n", 1)))
fs.mkdir(REL .. "/plan"); fs.mkdir(REL .. "/scripts/lua")
write("plan/modules.md", table.concat({
    "## Per-module table", "",
    "### a (4): MODULE-BOUND=3, KEEP-SHELL=1", "",
    "| script | lines | churn | refs | class |", "|---|---|---|---|---|",
    "| scripts/check-x.sh | 10 | 1 | 1 | MODULE-BOUND |",
    "| scripts/tool-a.sh | 5 | 1 | 1 | MODULE-BOUND |",
    "| scripts/check-ported.sh | 5 | 1 | 1 | MODULE-BOUND |",
    "| scripts/keep-a.sh | 1 | 1 | 1 | KEEP-SHELL |", "",
    "### b (1): MODULE-BOUND=1", "",
    "| scripts/check-y.sh | 4 | 1 | 1 | MODULE-BOUND |", "",
    "### c (1): MODULE-BOUND=1", "",
    "| scripts/audit-x.sh | 160 | 1 | 1 | MODULE-BOUND |", "",
    "### d (2): MIGRATE-NOW=1, MODULE-BOUND=1", "",
    "| scripts/big-queue.sh | 200 | 1 | 1 | MIGRATE-NOW |",
    "| scripts/hooks/nested.sh | 5 | 1 | 1 | MODULE-BOUND |", "" }, "\n"))
fs.mkdir(REL .. "/scripts/hooks")
write("scripts/big-queue.sh", n_lines("q", 200))
write("scripts/hooks/nested.sh", n_lines("h", 5))
write("scripts/tool-a.sh", n_lines("t", 5))
write("scripts/keep-a.sh", n_lines("k", 1))
write("scripts/lua/check-ported.lua", 'verdict.ok("ported")\n')
G({ "add", "-A" }); G({ "commit", "-qm", "a module table" })
local function module_change(ref, path, body)
    G({ "checkout", "-q", "-B", ref, "modbase" })
    write(path, body)
    G({ "add", "-A" }); G({ "commit", "-qm", "touch " .. path })
end
-- Every order modulo five, so no pick is missed.
local offered, stray = {}, ""
for i = 2000, 2004 do
    module_change("work/" .. i .. "-moda", "scripts/lua/test-check-x.lua", 'verdict.ok("x")\n')
    rc, o, e = judge(false, "modbase")
    offered[o:match("carried:shell%-to%-lua:due:(%S+)") or "none"] = true
    for _, f in ipairs({ "check-y.sh", "check-w.sh", "test-z.sh", "keep-a.sh" }) do
        if (o .. e):find(f, 1, true) then stray = stray .. " " .. f end
    end
end
check("MODULE: a change to module A is offered A's scripts and never one of another module",
    offered["scripts/check-x.sh"] and offered["scripts/tool-a.sh"] and not offered["none"] and stray == "",
    "strays:" .. stray .. " last out=[" .. o .. "] err=[" .. e .. "]")
rc, o = judge(true, "modbase")
check("MODULE SILENT: a change to module A that pays nothing is still refused at landing",
    rc == 1 and has_line(o, "violation:carried:shell-to-lua:silent"), "rc=" .. rc .. " out=[" .. o .. "]")
module_change("work/2010-port", "scripts/lua/check-ported.lua", 'verdict.ok("ported", 1)\n')
rc, o = judge(true, "modbase")
check("MODULE PORT: the Lua port of a listed script is in its module",
    rc == 1 and has_line(o, "violation:carried:shell-to-lua:silent"), "rc=" .. rc .. " out=[" .. o .. "]")
for _, c in ipairs({ { "no module", "scripts/check-w.sh", n_lines("w", 7) },
    { "a module with nothing small left", "scripts/lua/test-audit-x.lua", 'verdict.ok("a")\n' },
    { "a KEEP-SHELL script", "scripts/keep-a.sh", n_lines("k", 2) } }) do
    module_change("work/2011-none", c[2], c[3])
    rc, o, e = judge(true, "modbase")
    check("MODULE NOTHING: a change to " .. c[1] .. " owes nothing at landing",
        rc == 0 and has_line(o, "carried:shell-to-lua:not-due") and not e:find("Carried-Waiver", 1, true),
        "rc=" .. rc .. " out=[" .. o .. "] err=[" .. e .. "]")
end
for _, c in ipairs({ { "outside the area and over the ceiling", "scripts/big-queue.sh", 201 },
    { "in the area and over the ceiling", "scripts/audit-x.sh", 161 }, { "small", "scripts/check-x.sh", 11 },
    { "below scripts/", "scripts/hooks/nested.sh", 6 } }) do
    module_change("work/2014-edit", c[2], n_lines("e", c[3]))
    rc, o, e = judge(true, "modbase")
    local due = has_line(o, "carried:shell-to-lua:due:" .. c[2] .. " (" .. c[3] .. " lines)")
        and has_line(o, "violation:carried:shell-to-lua:silent") and has_line(e, "Carried-Waiver: shell-to-lua <reason>")
    G({ "commit", "-q", "--allow-empty", "-m", "waive", "-m", "Carried-Waiver: shell-to-lua too-big:" .. c[2] })
    local wrc = judge(true, "modbase")
    check("MODULE EDITED: a listed script " .. c[1] .. " owes its own port, and a waiver clears it",
        rc == 1 and due and wrc == 0, "rc=" .. rc .. " waived rc=" .. wrc .. " out=[" .. o .. "] err=[" .. e .. "]")
end
module_change("work/2015-nest", "scripts/lua/nested.lua", 'verdict.ok("n")\n')
G({ "rm", "-q", "scripts/hooks/nested.sh" }); G({ "commit", "-qm", "port nested" })
rc, o = judge(true, "modbase")
check("MODULE EDITED PAID: porting a listed script below scripts/ pays",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:retired-listed:scripts/hooks/nested.sh"), "rc=" .. rc .. " out=[" .. o .. "]")
module_change("work/2016-ren", "scripts/hooks/renamed.sh", n_lines("h", 5))
G({ "rm", "-q", "scripts/hooks/nested.sh" }); G({ "commit", "-qm", "rename nested" })
rc, o = judge(true, "modbase")
check("MODULE EDITED RENAMED: renaming one does not pay", not o:find(":paid:", 1, true), "rc=" .. rc .. " out=[" .. o .. "]")
module_change("work/2012-paid", "scripts/lua/tool-a.lua", 'verdict.ok("a")\n')
G({ "rm", "-q", "scripts/tool-a.sh" }); G({ "commit", "-qm", "retire tool-a" })
rc, o = judge(true, "modbase")
check("MODULE PAID: porting an offered script the counter does not count pays",
    rc == 0 and has_line(o, "carried:shell-to-lua:paid:retired-uncounted:scripts/tool-a.sh"), "rc=" .. rc .. " out=[" .. o .. "]")
module_change("work/2013-wvr", "scripts/check-x.sh", n_lines("x", 11))
G({ "commit", "-q", "--allow-empty", "-m", "waive", "-m", "Carried-Waiver: shell-to-lua too-big:scripts/tool-a.sh:5" })
write("crates/a.rs", "fn main() { let _ = 1; }\n"); G({ "commit", "-qam", "a later commit with no trailer" })
rc, o = judge(true, "modbase")
check("MODULE WAIVER: a trailer on a commit that is not HEAD counts",
    rc == 0 and has_line(o, "carried:shell-to-lua:waived:too-big:scripts/tool-a.sh:5"), "rc=" .. rc .. " out=[" .. o .. "]")
G({ "checkout", "-q", "base" })

run({ "rm", "-rf", R })

if #failed > 0 then
    verdict.emit("violation:carried-obligations-fixture:" .. #failed .. ":of:" .. (#passed + #failed), 1,
        "failed arms: " .. table.concat(failed, "; "))
end
verdict.ok("carried-obligations-fixture", #passed)
