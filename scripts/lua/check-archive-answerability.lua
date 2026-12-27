#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2861-4m38, order:964-js34, order:923-ws3r
-- @env TILLANDSIAS_ARCHIVE_CHECK_WORK TILLANDSIAS_ARCHIVER_PROFILE TILLANDSIAS_PLAN_BIN
-- @env CARGO_HOME RUSTUP_HOME RUSTUP_TOOLCHAIN RUSTFLAGS CARGO_BUILD_JOBS PATH
--
-- check-archive-answerability.lua — after an archive sweep, can the plan expert
-- still answer about archived work? Ported from check-archive-answerability.sh
-- (2861-4m38); the verdict lines, exit codes and profile lines are unchanged.
--
-- WHAT THIS ESTABLISHES, and why the ledger-shape checks do not.
-- archive-plan-packets.sh --check asserts the ready set is byte-identical across
-- a sweep and the sweep orphans no fragment events. Neither can see a CAPABILITY
-- loss: after archiving, `status <archived-id>` and `answer` returned
-- `unsupported` for all 550 archived packets (2026-08-20). That defect lives in
-- the query engine's reach over the ledger, not in the ledger.
--
-- So this runs the real sweep against a full COPY of the tree and then runs the
-- crate's own suite INSIDE that copy. The suite's fixtures resolve through
-- env!("CARGO_MANIFEST_DIR")/../.., which in the copy is the copy, so the same
-- assertions that pass against the live ledger are re-asked of the post-archive
-- one. That is why this is a tree copy and not a plan/ copy. THE LIVE LEDGER IS
-- NEVER TOUCHED: the sweep runs only against the copy.
--
-- COST: ~6 s with a warm $WORK/target (the first run on a host pays a cold
-- cargo build, ~90 s; $WORK/target is kept between runs for that reason). The
-- default work root is under the repository's ignored target/, not /tmp: forge
-- /tmp is a 256 MiB tmpfs and a cold Rust target alone exceeds it. Per-phase
-- timings print with TILLANDSIAS_ARCHIVER_PROFILE=1 (964-js34).
--
-- Exit codes are three-valued, like `plan grade`:
--   0 — the sweep ran and the post-archive suite is green;
--   1 — the sweep ran and something is RED (the regression);
--   2 — the check could not run (no toolchain, the suite never ran).
-- "The suite disagreed" and "the suite never ran" call for different actions;
-- conflating them is how a gate rots into a no-op that reports success.
--
-- Verdict grammar: one line, ok:<name>:<detail> or fail:<name>:<detail>,
-- detail lines after it. archive-plan-packets.sh --check reads the line.

local fixture = require "common.fixture"
local cp = require "common.proc"
local shell = require "common.shell"
local copy = require "common.archive_tree_copy"

local NAME = "archive-answerability"
local REPO_ROOT = fixture.repo_root()

local function run(argv, o)
    o = o or {}
    o.argv = argv
    o.timeout_ms = o.timeout_ms or 600000
    return cp.run(o)
end
local function write(path, body) return run({ "tee", path }, { stdin = body }) end
local function read(path) return run{ "cat", path }.stdout or "" end
local function sq(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end

local KEEP = false
for _, a in ipairs(arg or {}) do
    if a == "--keep" then KEEP = true
    else verdict.emit("fail:" .. NAME .. ":unknown-argument:" .. a, 2) end
end

-- A STABLE work root, not a mktemp one: the cargo target dir under it survives
-- between runs, and cargo's fingerprints embed absolute source paths, so a fresh
-- root every run is a full rebuild every run. A forge whose checkout is a v9fs
-- share builds in /root/.cache instead (a 9p target dir is slow and can fill the
-- host), keyed by the checkout path.
local WORK = env.get("TILLANDSIAS_ARCHIVE_CHECK_WORK") or ""
if WORK == "" then
    local fstype = text.trim(run{ "stat", "-f", "-c", "%T", REPO_ROOT }.stdout or "")
    if fstype == "v9fs" and run{ "test", "-w", "/root" }.outcome == "ran" then
        local ck = (run({ "cksum" }, { stdin = REPO_ROOT }).stdout or ""):match("^(%d+)") or "0"
        WORK = "/root/.cache/tillandsias-archive-answerability-" .. ck
    else
        WORK = REPO_ROOT .. "/target/archive-answerability"
    end
end
local TREE, LOG = WORK .. "/tree", WORK .. "/log"
if run{ "mkdir", "-p", WORK }.outcome ~= "ran" then
    verdict.emit("fail:" .. NAME .. ":cannot-create-workdir:" .. WORK, 2)
end

-- One check per work root at a time: two archivers sharing $WORK would wipe
-- each other's tree mid-suite. The lock is held by a child for the whole run
-- (a Lua script cannot hold an fd); it lets go when the release file appears,
-- or within a second of this runner exiting (3063-j9p2), and after two hours
-- at most. 3063-j9p2: it used to wait only for the release file, so a gate
-- killed mid-check left the holder, reparented to systemd --user, keeping
-- the lock for up to 2 h; every later check failed lock-timeout and the land
-- queue read trunk red (macuahuitl, runs 421 and 429). The runner's PID is
-- the parent of a child this script starts.
local holder, RELEASE
if fixture.which("flock") then
    local MARK = WORK .. "/.lock.held." .. tostring(time.now_ms())
    RELEASE = MARK .. ".release"
    -- No /proc (darwin): "" here, and the holder waits as it did before.
    local RUNNER_PID = (run{ "cat", "/proc/self/stat" }.stdout or ""):match("^%d+ %b() %S+ (%d+)") or ""
    holder = proc.spawn({ argv = { "flock", "-w", "600", "-E", "75", WORK .. "/.lock", "sh", "-c",
        ': > "$1"; n=0; while [ ! -e "$2" ] && [ "$n" -lt 7200 ] && { [ -z "$3" ] || kill -0 "$3" 2>/dev/null; }; do sleep 1; n=$((n+1)); done; rm -f "$1" "$2"',
        "sh", MARK, RELEASE, RUNNER_PID }, timeout_ms = 9000000 })
    local held = false
    -- 600 s, inside check-archiver-ready-set's 900 s budget, so a held lock
    -- answers lock-timeout instead of the caller timing out (3063-j9p2).
    for _ = 1, 6100 do
        if run{ "test", "-e", MARK }.outcome == "ran" then held = true; break end
        run{ "sleep", "0.1" }
    end
    if not held then
        holder:kill()
        verdict.emit("fail:" .. NAME .. ":cannot-create-workdir:lock-timeout:" .. WORK, 2)
    end
end

local function release()
    if holder then write(RELEASE, ""); holder:wait(); holder = nil end
end

local function finish(line, code, detail)
    if not KEEP then run{ "rm", "-rf", TREE } end
    release()
    verdict.emit(line, code, detail)
end

run{ "rm", "-rf", TREE, LOG }
if run{ "mkdir", "-p", TREE, LOG }.outcome ~= "ran" then
    finish("fail:" .. NAME .. ":cannot-create-workdir:" .. WORK, 2)
end

local PROFILE = (env.get("TILLANDSIAS_ARCHIVER_PROFILE") or "") ~= ""
local t0, last = 0, 0
local function phase(name)
    if not PROFILE then return end
    local now = time.now_ms()
    if last == 0 then t0, last = now, now; return end
    log.raw(string.format("[answerability-profile] %-22s %6sms", name, tostring(math.floor(now - last))))
    last = now
end
phase("start")

local ok, why = copy.copy{ root = REPO_ROOT, tree = TREE, log = LOG, work = WORK }
if not ok then KEEP = true; finish("fail:" .. NAME .. ":" .. why, 1) end
phase("tree-copy")

if run{ "test", "-f", TREE .. "/plan/index.yaml" }.outcome ~= "ran" then
    finish("fail:" .. NAME .. ":copy-missing-plan-index", 1)
end

local PLAN_BIN = fixture.plan_binary()
if PLAN_BIN == "" then
    finish("fail:" .. NAME .. ":no-runnable-plan-binary — the archiver decides closure from the fold and cannot run without one", 1)
end
phase("resolve-plan-binary")

local function ready(tag)
    local r = run{ PLAN_BIN, "--index", TREE .. "/plan/index.yaml", "ready" }
    write(WORK .. "/ready_" .. tag .. ".txt", r.stdout or "")
    write(LOG .. "/ready_" .. tag .. ".err", r.stderr or "")
    return r
end
local function count_lines(s) local n = 0; for _ in (s or ""):gmatch("\n") do n = n + 1 end; return n end

local before = ready("before")
if before.outcome ~= "ran" then KEEP = true; finish("fail:" .. NAME .. ":ready-listing-failed-before-sweep", 1) end
phase("ready-before")

-- The sweep, run in the copy by the copy's own archiver.
local sweep = shell.run("answerability-sweep",
    "export TILLANDSIAS_PLAN_BIN=" .. sq(PLAN_BIN) .. "\nexec ./scripts/archive-plan-packets.sh 2>&1\n",
    { cwd = TREE, timeout_ms = 1800000 })
write(LOG .. "/sweep.out", sweep.stdout or "")
if sweep.outcome ~= "ran" then KEEP = true; finish("fail:" .. NAME .. ":sweep-failed:see-" .. LOG .. "/sweep.out", 1) end
local archived = 0
for f in (run{ "ls", TREE .. "/plan/archive" }.stdout or ""):gmatch("[^\n]+") do
    if f:match("%.yaml$") then
        -- Lines that contain it, as `grep -c` counts, not occurrences.
        for l in read(TREE .. "/plan/archive/" .. f):gmatch("[^\n]+") do
            if l:find("packet_id:", 1, true) then archived = archived + 1 end
        end
    end
end
phase("sweep")

local after = ready("after")
if after.outcome ~= "ran" then KEEP = true; finish("fail:" .. NAME .. ":ready-listing-failed-after-sweep", 1) end
local nb, na = count_lines(before.stdout), count_lines(after.stdout)
if (before.stdout or "") ~= (after.stdout or "") then
    local d = run{ "diff", "-u", WORK .. "/ready_before.txt", WORK .. "/ready_after.txt" }
    write(WORK .. "/ready_diff.txt", d.stdout or "")
    local head, n = {}, 0
    for l in (d.stdout or ""):gmatch("[^\n]*\n?") do
        n = n + 1; if n > 20 or l == "" then break end
        head[#head + 1] = (l:gsub("\n$", ""))
    end
    KEEP = true
    finish("fail:" .. NAME .. ":sweep-changed-the-ready-set:" .. nb .. "->" .. na, 1, table.concat(head, "\n"))
end
phase("ready-after")

-- The crate's suite, re-asked of the post-archive copy. The environment goes
-- through a shell because a cargo child needs names the door would drop.
local pre = "export CARGO_TARGET_DIR=" .. sq(WORK .. "/target") .. "\nexport TILLANDSIAS_PLAN_BIN=" .. sq(PLAN_BIN) .. "\n"
for _, k in ipairs{ "CARGO_HOME", "RUSTUP_HOME", "RUSTUP_TOOLCHAIN", "RUSTFLAGS", "CARGO_BUILD_JOBS" } do
    local v = env.get(k)
    if v and v ~= "" then pre = pre .. "export " .. k .. "=" .. sq(v) .. "\n" end
end
local ct = shell.run("answerability-suite",
    pre .. "exec cargo test --offline -p tillandsias-plan --lib </dev/null 2>&1\n",
    { cwd = TREE, timeout_ms = 1800000 })
local cout = ct.stdout or ""
write(LOG .. "/cargo-test.out", cout)
phase("cargo-test")
if PROFILE then
    log.raw(string.format("[answerability-profile] %-22s %6sms", "TOTAL", tostring(math.floor(time.now_ms() - t0))))
end

local summary
for l in cout:gmatch("[^\n]+") do if l:match("^test result:") then summary = l end end
-- Every line, blank ones included: the failure detail window counts lines as sed does.
local lines = {}
for l in (cout:gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
-- A suite that timed out, was killed or had its capture clipped gave no whole
-- answer: that is "never ran", exit 2, even if a summary line slipped through.
if ct.outcome == "could-not-run" then summary = nil end
if not summary then
    KEEP = true
    local tail = {}
    for i = math.max(1, #lines - 19), #lines do tail[#tail + 1] = lines[i] end
    finish("fail:" .. NAME .. ":suite-did-not-run — cargo produced no 'test result:' line (rc=" .. tostring(ct.code) .. (ct.outcome == "could-not-run" and (", " .. tostring(ct.why)) or "") ..
        "); this is a HARNESS failure, not an archival regression", 2, table.concat(tail, "\n"))
end
local passed = summary:match("result: %S+ (%d+) passed") or "?"
local failed = summary:match("passed; (%d+) failed") or "?"
local total = "?"
if passed ~= "?" and failed ~= "?" then total = tostring(tonumber(passed) + tonumber(failed)) end

if ct.outcome ~= "ran" then
    local d = { "--- failing tests ---" }
    local n = 0
    for _, l in ipairs(lines) do
        if l == "failures:" or l:match("^    [a-z].*::") then n = n + 1; if n <= 40 then d[#d + 1] = l end end
    end
    d[#d + 1] = "--- first failure detail ---"
    local on, m = false, 0
    for _, l in ipairs(lines) do
        if l == "failures:" then on = true end
        if on then m = m + 1; if m <= 60 then d[#d + 1] = l end end
        if on and l:match("^test result:") then break end
    end
    KEEP = true
    finish("fail:" .. NAME .. ":post-archive-suite-red:" .. passed .. "-passed-" .. failed .. "-failed-after-archiving-" ..
        archived .. "-packets", 1, table.concat(d, "\n"))
end

finish("ok:" .. NAME .. ":" .. passed .. "/" .. total .. " after archiving " .. archived ..
    " packets, ready set unchanged at " .. na, 0)
