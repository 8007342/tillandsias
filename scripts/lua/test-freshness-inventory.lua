#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:606-vaua, order:768-9eut, order:1038-d7vw, order:2899-pgj3
--
-- test-freshness-inventory.lua — scripts/lua/freshness-inventory.lua classifies every
-- kind of record, refuses an empty inventory, and picks a replayable next target.
-- (The .sh it ported carried the first six of these as --self-test.)
-- Each run is the real script on a constructed directory; the tracked/excluded half
-- of the inventory is asserted on the real tree, at the end.
--
-- Verdict: ok:test-freshness-inventory:<n> | violation:freshness-inventory:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("freshness-inventory")
local SUBJECT = "scripts/lua/freshness-inventory.lua"
if not fs.exists(SUBJECT) then T:refuse("no-subject", SUBJECT .. " is missing") end
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:freshness-inventory:no-plan-binary", 3) end

local DAYS = 30
local function day(offset) return os.date("!%Y-%m-%d", os.time() + offset * 86400) end
local function record(date, verdict_word, lead)
    return (lead or "# ") .. "freshness: auditor=t date=" .. date .. " verdict=" .. (verdict_word or "refreshed") .. " scope=x\n"
end

-- report: the subject's output over `files` (name -> body), and its exit code.
local n = 0
local function report(files, seed, extra)
    n = n + 1
    local dir = T:scratch().rel .. "/case" .. n
    fs.mkdir(dir)
    for name, body in pairs(files) do fs.write(dir .. "/" .. name, body) end
    local e = { FRESHNESS_FIXTURE_DIR = dir, FRESHNESS_THRESHOLD_DAYS = tostring(DAYS), FRESHNESS_SEED = seed or "s" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PB, "script", "run", SUBJECT, cwd = fixture.repo_root(), env = e }
    return "\n" .. (r.stdout or "") .. "\n", r.code
end
local function has(o, line) return o:find("\n" .. line .. "\n", 1, true) ~= nil end
local function says(o, prefix) return o:find("\n" .. prefix, 1, true) ~= nil end

-- ── classification ──────────────────────────────────────────────────────────
local o, code = report({
    ["fresh.sh"] = record(day(0)),
    ["boundary.sh"] = record(day(-DAYS)),
    ["stale.sh"] = record(day(-DAYS - 1), "updated"),
    ["malformed.sh"] = record("2026-99-99"),
    ["noday.sh"] = record("2026-02-30"),
    ["short.sh"] = record("2026-08"),
    ["future.sh"] = record(day(5)),
    ["unstamped.sh"] = "#!/bin/sh\n",
})
T:arm("a report exits 0", code == 0, code)
T:arm("one day past the threshold is stale, with its age, verdict and date",
    has(o, "freshness-stale: stale.sh " .. (DAYS + 1) .. " updated " .. day(-DAYS - 1)), o)
T:arm("exactly at the threshold is fresh", not says(o, "freshness-stale: boundary.sh"), o)
T:arm("today is fresh", not says(o, "freshness-stale: fresh.sh"), o)
T:arm("a date that does not exist is malformed", has(o, "freshness-malformed: malformed.sh 2026-99-99 (date did not convert)")
    and has(o, "freshness-malformed: noday.sh 2026-02-30 (date did not convert)"), o)
T:arm("a date of the wrong shape is malformed", has(o, "freshness-malformed: short.sh 2026-08 (not ISO-8601)"), o)
T:arm("a future date is clock skew, not stale", has(o, "freshness-clock-skew: future.sh " .. day(5) .. " (future-dated; clamped fresh)")
    and not says(o, "freshness-stale: future.sh"), o)
T:arm("an unstamped file is its own line, and the next target", has(o, "freshness-unstamped: unstamped.sh")
    and has(o, "freshness-next: unstamped.sh source=unstamped seed=s"), o)
T:arm("the counts cover every file", has(o, "freshness-inventory: 8 components, 7 stamped, 1 unstamped")
    and has(o, "freshness-coverage: 87.5% (7/8 delta=unknown)"), o)
T:arm("the stamp line carries verdict, date and auditor", has(o, "freshness-stamp: stale.sh updated " .. day(-DAYS - 1) .. " t"), o)

-- ── the record grammar ──────────────────────────────────────────────────────
o = report({
    ["hash.sh"] = record(day(0)),
    ["slash.sh"] = record(day(0), "refreshed", "// "),
    ["star.sh"] = record(day(0), "refreshed", " * "),
    ["bare.sh"] = record(day(0), "refreshed", ""),
    ["html.sh"] = record(day(0), "obsoleted", "<!-- # "),
    ["html2.sh"] = record(day(0), "refreshed", "<!-- "),
    ["lua.sh"] = record(day(0), "refreshed", "-- "),
    ["lua3.sh"] = record(day(0), "refreshed", "--- "),
    ["first.sh"] = "#!/bin/sh\n" .. record(day(-2), "updated") .. record(day(-9)),
    ["prose.sh"] = "# see the freshness: record below\n" .. record(day(-3)),
})
T:arm("every leader of the grammar is a stamp", has(o, "freshness-inventory: 10 components, 10 stamped, 0 unstamped"), o)
T:arm("the first record in a file wins", has(o, "freshness-stamp: first.sh updated " .. day(-2) .. " t"), o)
T:arm("a line that only mentions freshness: does not hide the record", has(o, "freshness-stamp: prose.sh refreshed " .. day(-3) .. " t"), o)
T:arm("with everything stamped, the oldest stamp is next", has(o, "freshness-next: prose.sh source=stale seed=s"), o)
o = report({
    ["word.sh"] = record(day(0), "checked"),
    ["quoted.sh"] = 'echo "' .. record(day(0)),
    ["code.sh"] = "local n = 1 " .. record(day(0), "refreshed", "-- "),
    ["alpha.sh"] = record("yesterday"),
    ["ok.sh"] = record(day(0)),
})
T:arm("an unknown verdict, a quoted record and a worded date are not stamps",
    has(o, "freshness-inventory: 5 components, 1 stamped, 4 unstamped"), o)

o = report({ ["timed.sh"] = record(day(-DAYS - 1) .. "T10:00:00Z") })
T:arm("a record dated to the second is aged by its day", has(o, "freshness-stale: timed.sh " .. (DAYS + 1) .. " refreshed " .. day(-DAYS - 1) .. "T10:00:00Z"), o)

-- ── the next target ─────────────────────────────────────────────────────────
local many = {}
for i = 1, 40 do many[("f%02d.sh"):format(i)] = "x\n" end
local function next_of(seed) return (report(many, seed)):match("\nfreshness%-next: (%S+) ") end
local a, b = next_of("one"), next_of("one")
T:arm("a seed names one target", a and a == b, tostring(a) .. " / " .. tostring(b))
local seen, kinds = {}, 0
for i = 1, 6 do local t = next_of("seed" .. i) or "?"; if not seen[t] then seen[t] = true; kinds = kinds + 1 end end
T:arm("other seeds move through the backlog", kinds >= 3, kinds)

-- ── refusals ────────────────────────────────────────────────────────────────
o, code = report({ ["notes.txt"] = "x\n" })
T:arm("an inventory of nothing is refused, not reported as 0/0",
    code == 1 and has(o, "blocked:freshness-inventory:empty-inventory") and not says(o, "freshness-coverage:"), o)

-- ── the threshold's owner, and the real tree ────────────────────────────────
local yaml_days = fs.read("methodology.yaml"):match("\n    canonical_threshold:.-\n%s+age_days:%s*(%d+)")
T:arm("methodology.yaml states the threshold", yaml_days, "no age_days under canonical_threshold")
if yaml_days then
    local late = { ["late.sh"] = record(day(-tonumber(yaml_days) - 1)), ["edge.sh"] = record(day(-tonumber(yaml_days))) }
    o = report(late, "s", { FRESHNESS_THRESHOLD_DAYS = "" })
    T:arm("with no override the threshold is methodology.yaml's", says(o, "freshness-stale: late.sh ") and not says(o, "freshness-stale: edge.sh "), o)
end
-- A repository of its own: what is tracked, generated, untracked, built or a link.
local repo = T:git_repo("tree")
local function put(rel, body)
    fs.mkdir(repo.rel .. "/" .. rel:match("^(.*)/[^/]+$"))
    fs.write(repo.rel .. "/" .. rel, body)
end
local TRACKED = { "scripts/a.sh", "scripts/lib/b.c", "images/default/entry.yaml", "cheatsheets/c.md",
    "openspec/litmus-tests/l.yaml", "openspec/specs/s/spec.md", "methodology/m.yml", "crates/x/src/lib.rs" }
for _, rel in ipairs(TRACKED) do put(rel, "x\n") end
put("scripts/a.sh", record(day(-8)))
put("scripts/notes.txt", "x\n")
put("crates/x/target/gen.rs", "x\n")
put("images/default/cheatsheets/c.md", "x\n")
put("plan/p.md", "x\n")
fs.write(repo.rel .. "/methodology.yaml", "component_freshness:\n    coverage_target:\n      scope: a-ruled-scope\n"
    .. "    canonical_threshold:\n      age_days: 7\n      clock_semantics: x\n    other:\n      scope: wrong\n")
if fixture.makes_links() then
    T:must{ "ln", "-s", "a.sh", repo.abs .. "/scripts/link.sh" }
else
    out.line("skip: the tree has no symlink: this host makes none (Windows)")
end
T:must{ "git", "-C", repo.abs, "add", "-A" }
put("scripts/stray.sh", "x\n")
local ABS = fixture.repo_root() .. "/" .. SUBJECT
local function in_repo()
    local r = T:run{ PB, "script", "run", ABS, cwd = repo.abs, env = { FRESHNESS_SEED = "s" } }
    return "\n" .. (r.stdout or "") .. "\n", r.code
end
o, code = in_repo()
local missing = {}
for _, rel in ipairs(TRACKED) do
    if not (says(o, "freshness-unstamped: " .. rel) or says(o, "freshness-stamp: " .. rel .. " ")) then missing[#missing + 1] = rel end
end
T:arm("each subset tree contributes its tracked files, and nothing else does", code == 0 and #missing == 0
    and has(o, "freshness-inventory: 8 components, 1 stamped, 7 unstamped"), table.concat(missing, " ") .. o)
T:arm("a generated copy and an untracked file are excluded and counted; a symlink is neither",
    has(o, "freshness-target: scope=a-ruled-scope excluded=2 denominator_delta=unknown source=methodology.yaml"), o)
T:arm("the repository's own methodology.yaml sets the threshold", has(o, "freshness-stale: scripts/a.sh 8 refreshed " .. day(-8)), o)
put("scripts/lib/b.c", record(day(0), "updated", "// "))
T:must{ "git", "-C", repo.abs, "add", "scripts/stray.sh" }
o = in_repo()
T:arm("the next run reports both changes, apart", has(o, "freshness-coverage: 22.2% (2/9 delta=+1)")
    and says(o, "freshness-target: scope=a-ruled-scope excluded=1 denominator_delta=+1 "), o)
fs.write(repo.rel .. "/target/freshness-inventory.last", "3 2026-01-01\n")
o = in_repo()
T:arm("a cache with no total gives no invented denominator change", has(o, "freshness-coverage: 22.2% (2/9 delta=-1)")
    and says(o, "freshness-target: scope=a-ruled-scope excluded=1 denominator_delta=unknown "), o)
-- 2900-88fw: Lua, under scripts/ and lib/lua/ only.
put("scripts/lua/new.lua", "return 1\n")
put("lib/lua/common/old.lua", record(day(-8), "updated", "-- "))
put("lib/other/no.lua", "return 1\n")
T:must{ "git", "-C", repo.abs, "add", "scripts/lua/new.lua", "lib" }
o = in_repo()
T:arm("an unstamped .lua lowers coverage and a stamped one counts as stamped", has(o, "freshness-unstamped: scripts/lua/new.lua")
    and has(o, "freshness-stamp: lib/lua/common/old.lua updated " .. day(-8) .. " t") and has(o, "freshness-coverage: 27.3% (3/11 delta=+1)")
    and says(o, "freshness-target: scope=a-ruled-scope excluded=1 denominator_delta=+2 "), o)
T:arm("a .lua with an old stamp is stale", has(o, "freshness-stale: lib/lua/common/old.lua 8 updated " .. day(-8)), o)
T:arm("a .lua outside the two trees is not a component", not text.contains(o, "lib/other/no.lua"), o)
T:must{ "git", "-C", repo.abs, "rm", "-q", "--cached", "lib/lua/common/old.lua" }
o = in_repo()
T:arm("an unstamped .lua alone takes 2/9 to 2/10", has(o, "freshness-coverage: 20.0% (2/10 delta=-1)"), o)
T:must{ "git", "-C", repo.abs, "rm", "-q", "--cached", "scripts/lua/new.lua" }
T:must{ "rm", "-f", repo.abs .. "/scripts/stray.sh" }
o, code = in_repo()
T:arm("a tracked file that is gone from disk is not a component", code == 0 and has(o, "freshness-inventory: 8 components, 2 stamped, 6 unstamped"), o)
fs.write(repo.rel .. "/.git/index", "not an index\n")
o, code = in_repo()
T:arm("a git that lists nothing is could-not-run, not a number", code == 3
    and has(o, "could-not-run:freshness-inventory:git-ls-files-failed") and not says(o, "freshness-coverage:"), tostring(code) .. o)
T:finish({ ok = function(k) return "ok:test-freshness-inventory:" .. k end })
