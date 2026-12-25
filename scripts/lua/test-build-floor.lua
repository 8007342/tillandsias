#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH HOME
-- @trace order:2130-fl0r
--
-- test-build-floor.lua: scripts/lua/build-floor.lua goes red for the RIGHT
-- reason, on a scratch git repo it is pointed at (never this checkout):
--   1 a clean change: ok:floor, under the 120 s budget
--   2 a changed .lua that does not parse: violation:floor:lua-parse
--   3 a changed .rs that is not rustfmt-clean: violation:floor:fmt
--   4 a changed litmus of size:long is SKIPPED BY NAME, not silently
--   5 a packet naming litmus:<x> that does not exist: violation:floor:litmus-missing:<x>
--   6 a row that only QUOTES a verdict containing "-litmus:" (ok:x-litmus:y:5/5) names
--     no litmus; it was read as litmus-missing:y and reddened the floor (2626-yzqe)
--   7 a litmus whose every step named a skip is NOT-RUN by name, not "ran"; a passing control is ran (2638-u5pu)
-- Each sabotage asserts it changed what it meant to (a no-op sabotage reads
-- exactly like a passing check).
-- Verdict: ok:build-floor:10-arms (0) | violation:build-floor:<arm>:<why> (1)
local BIN = require("common.fixture").named_plan_binary()
if BIN == nil or BIN == "" then BIN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
local function run(argv, ms) return proc.run{ argv = argv, timeout_ms = ms or 60000 } end
local root = text.trim(run({ "git", "rev-parse", "--show-toplevel" }, 5000).stdout or "")
-- Run bare, fall back to the checkout's own build (as check-stale-ready-rows does).
if (BIN == nil or BIN == "") and root ~= "" and run({ "test", "-x", root .. "/target/release/tillandsias-plan" }, 5000).ok then
    BIN = root .. "/target/release/tillandsias-plan"
end
if BIN == nil or BIN == "" then verdict.could_not_run("build-floor", "no-plan-binary — set TILLANDSIAS_PLAN_BIN or cargo build --release -p tillandsias-plan") end
local FLOOR = root .. "/scripts/lua/build-floor.lua"
local stamp = time.iso_utc():gsub("%W", "") .. "-" .. tostring(math.random(100000, 999999))
local S = root .. "/target/plan-scratch/build-floor-" .. stamp
fs.mkdir(S .. "/openspec/litmus-tests")
fs.mkdir(S .. "/plan/index.d")
fs.mkdir(S .. "/src")
local function g(args)
    local a = { "git", "-C", S, "-c", "user.email=f@x.invalid", "-c", "user.name=f" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    return run(a, 30000)
end
g({ "init", "-q", "-b", "main" })
fs.write(S .. "/Cargo.toml", '[package]\nname = "floorfx"\nversion = "0.1.0"\nedition = "2021"\n')
fs.write(S .. "/src/main.rs", "fn main() {}\n")
fs.write(S .. "/plan/index.d/a.yaml", "packets:\n  - order: 9999-test\n")
-- 2781-9jud: the floor refuses a named litmus bound under no spec, so the scratch
-- tree binds the ones the arms below run (a real diff adding a litmus binds it too).
fs.write(S .. "/openspec/litmus-bindings.yaml", "specs:\n- spec_id: floorfx\n  litmus_tests:\n  - litmus:slow-thing\n  - litmus:display-thing\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "base" })
local BASE = text.trim(g({ "rev-parse", "HEAD" }).stdout or "")

-- The floor is pointed at the scratch repo by TILLANDSIAS_FLOOR_ROOT (no cd:
-- a native Windows process resolves a bare `bash` to WSL's).
local function floor()
    local r = proc.run{ argv = { BIN, "script", "run", FLOOR }, timeout_ms = 180000,
        env = { TILLANDSIAS_FLOOR_ROOT = S, TILLANDSIAS_FLOOR_BASE = BASE, TILLANDSIAS_FLOOR_ORDER = "9999-test" } }
    local o = (r.stdout or "") .. "\n" .. (r.stderr or "")
    local last = text.trim(r.stdout or ""):match("([^\n]*)$") or ""
    return last, r.code, o
end
local function reset()
    g({ "reset", "-q", "--hard", BASE }); g({ "clean", "-qfd" })
end
local function fail(arm, why) run({ "rm", "-rf", S }); verdict.emit("violation:build-floor:" .. arm .. ":" .. why, 1) end

-- 1 clean
fs.write(S .. "/notes.lua", "return 1\n")
local t0 = time.now_ms()
local v, code, o1 = floor()
if code ~= 0 then log.raw(o1) end
if code ~= 0 or not v:find("^ok:floor:") then fail(1, "clean-change-not-ok:" .. v) end
if time.now_ms() - t0 > 120000 then fail(1, "over-120s") end
reset()

-- 2 lua parse
fs.write(S .. "/bad.lua", "local x = = 1\n")
if not (fs.read(S .. "/bad.lua") or ""):find("= =", 1, true) then fail(2, "sabotage-changed-nothing") end
v, code = floor()
if code ~= 1 or not v:find("lua-parse", 1, true) then fail(2, "unparsed-lua-not-red:" .. v) end
reset()

-- 3 fmt
fs.write(S .. "/src/main.rs", "fn main(){let x=1;println!(\"{}\",x);}\n")
v, code = floor()
if v:find("could-not-run:floor:cargo", 1, true) then
    log.raw("skip: arm 3 — no cargo fmt at this locus")
elseif code ~= 1 or not v:find("fmt:", 1, true) then fail(3, "unformatted-rs-not-red:" .. v) end
reset()

-- 4 a long litmus is skipped by name
fs.mkdir(S .. "/openspec/litmus-tests")
fs.write(S .. "/openspec/litmus-tests/litmus-slow-thing.yaml", "name: litmus:slow-thing\nsize: long\n")
local _, c4, o4 = floor()
if c4 ~= 0 or not o4:find("slow-thing(size:long)", 1, true) then fail(4, "long-litmus-not-skipped-by-name:" .. tostring(c4)) end
reset()

-- 5 the packet names a litmus that does not exist
fs.write(S .. "/plan/index.d/b.yaml", "packets:\n  - order: 9999-test\n    verifiable_closure: litmus:ghost-test\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "row" })
v, code = floor()
if code ~= 1 or not v:find("litmus-missing:ghost-test", 1, true) then fail(5, "missing-litmus-not-red:" .. v) end
reset()

-- 5b the packet retires a litmus whose yaml THIS diff deletes: retired:<x>,
-- not litmus-missing (2114-sdj6). The arm-5 commit above is the negative
-- control: ghost-test is named and absent but deleted by nothing, and stays red.
fs.mkdir(S .. "/openspec/litmus-tests")
fs.write(S .. "/openspec/litmus-tests/litmus-old-thing.yaml", "name: litmus:old-thing\nsize: quick\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "old litmus" })
local B5 = text.trim(g({ "rev-parse", "HEAD" }).stdout or "")
fs.write(S .. "/plan/index.d/r.yaml", "packets:\n  - order: 9999-test\n    context: retire litmus:old-thing\n")
g({ "rm", "-q", "openspec/litmus-tests/litmus-old-thing.yaml" })
g({ "add", "-A" }); g({ "commit", "-q", "-m", "retire" })
if fs.exists(S .. "/openspec/litmus-tests/litmus-old-thing.yaml") then fail("5b", "sabotage-changed-nothing") end
local r5 = proc.run{ argv = { BIN, "script", "run", FLOOR }, timeout_ms = 180000,
    env = { TILLANDSIAS_FLOOR_ROOT = S, TILLANDSIAS_FLOOR_BASE = B5, TILLANDSIAS_FLOOR_ORDER = "9999-test" } }
local o5 = (r5.stdout or "") .. "\n" .. (r5.stderr or "")
if r5.code ~= 0 or o5:find("litmus-missing:old-thing", 1, true) or not o5:find("retired:old-thing", 1, true) then
    fail("5b", "deleted-litmus-not-retired:rc=" .. tostring(r5.code))
end
reset()

-- 6 a row that QUOTES a verdict containing "-litmus:" names no litmus (2626-yzqe)
fs.write(S .. "/plan/index.d/c.yaml", "packets:\n  - order: 9999-test\n    notes: \"reports ok:tool-materialize-litmus:arm-surfaced:5/5\"\n")
if not (fs.read(S .. "/plan/index.d/c.yaml") or ""):find("-litmus:arm-surfaced", 1, true) then fail(6, "sabotage-changed-nothing") end
g({ "add", "-A" }); g({ "commit", "-q", "-m", "prose row" })
v, code = floor()
if v:find("litmus-missing:arm-surfaced", 1, true) or code ~= 0 then fail(6, "quoted-verdict-read-as-a-litmus:" .. v) end
reset()

-- 7 a test whose every step named a skip asked no question: NOT-RUN by name,
-- never "ran" (2638-u5pu). A stub runner stands in for run-litmus-test.sh and
-- prints the runner's own verdict line; the control reports a pass and must
-- count as ran, so a floor that called everything not-run would go red here.
fs.mkdir(S .. "/scripts"); fs.mkdir(S .. "/openspec/litmus-tests")
local function stub(passed, skipped)
    fs.write(S .. "/scripts/run-litmus-test.sh", "#!/usr/bin/env bash\necho 'skip:display-thing:no-display'\n"
        .. "echo 'Test Verdicts: passed=" .. passed .. " advisory=0 skipped=" .. skipped .. " not-run=0 failed=0' >&2\nexit 0\n")
end
stub(0, 1)
fs.write(S .. "/openspec/litmus-tests/litmus-display-thing.yaml", "name: litmus:display-thing\nsize: e2e\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "display litmus" })
local o7
v, code, o7 = floor()
if code ~= 0 or not v:find("litmus=0ran/0skipped/1not-run", 1, true)
    or not o7:find("display-thing(skip:display-thing:no-display)", 1, true) then
    fail(7, "all-skip-test-not-named-not-run:" .. v)
end
stub(1, 0)
v, code = floor()
if code ~= 0 or not v:find("litmus=1ran/0skipped/0not-run", 1, true) then fail(7, "control-pass-not-counted-ran:" .. v) end


-- 8 (2781-9jud) a TOMBSTONED litmus the row names is retired:<x> and never run;
-- one neither bound nor tombstoned is refused with its remedy. Arm 7's bound
-- display-thing, run through the same stub, is the control that a bound one runs.
fs.write(S .. "/openspec/litmus-tests/litmus-gone-thing.yaml", "# @tombstone retired by the fixture\nname: litmus:gone-thing\nstatus: retired\nsize: quick\n")
fs.write(S .. "/openspec/litmus-tests/litmus-loose-thing.yaml", "name: litmus:loose-thing\nsize: quick\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "tombstoned and loose litmus" })
local B8 = text.trim(g({ "rev-parse", "HEAD" }).stdout or "")
local function floor_at(base)
    local r = proc.run{ argv = { BIN, "script", "run", FLOOR }, timeout_ms = 180000,
        env = { TILLANDSIAS_FLOOR_ROOT = S, TILLANDSIAS_FLOOR_BASE = base, TILLANDSIAS_FLOOR_ORDER = "9999-test" } }
    return text.trim(r.stdout or ""):match("([^\n]*)$") or "", r.code, (r.stdout or "") .. "\n" .. (r.stderr or "")
end
fs.write(S .. "/plan/index.d/t.yaml", "packets:\n  - order: 9999-test\n    verifiable_closure: litmus:gone-thing\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "row names the tombstoned one" })
local o8a
v, code, o8a = floor_at(B8)
if code ~= 0 or not o8a:find("retired:gone-thing", 1, true) or not v:find("litmus=0ran/", 1, true) then
    fail("8a", "tombstoned-litmus-not-retired:" .. v)
end
g({ "reset", "-q", "--hard", B8 })
fs.write(S .. "/plan/index.d/u.yaml", "packets:\n  - order: 9999-test\n    verifiable_closure: litmus:loose-thing\n")
g({ "add", "-A" }); g({ "commit", "-q", "-m", "row names the loose one" })
local o8b
v, code, o8b = floor_at(B8)
if code ~= 1 or not v:find("litmus-unbound:loose-thing", 1, true) or not o8b:find("remedy: bind it", 1, true) then
    fail("8b", "unbound-litmus-not-refused:" .. v)
end
run({ "rm", "-rf", S })
verdict.emit("ok:build-floor:10-arms", 0)
