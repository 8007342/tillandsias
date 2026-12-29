#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2778-2fby, order:2778-66qw, spec:expert-serve-grounded-pipeline
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- experts-acceptance-a.lua — the FROZEN task set and runner for acceptance (a)
-- of openspec change local-experts-router-pipeline (task 3.2, ZC-6a): a tiny
-- coding model on small repo tasks judged ONLY by tests, in three arms —
-- alone, with Experts, and a larger local model alone.
--
-- The coordinator's ruling (2778-66qw): the task set and the pass margins are
-- fixed and committed BEFORE any arm runs. They live in
-- benchmarks/experts-acceptance-a/ (manifest.yaml holds the sha256 of every
-- task dir, the set's sha256, the margins and the guard rules).
--
-- MODES (argv[1]):
--   hash                 print each task's sha256 and the set's sha256
--   verify-hashes        recompute every hash and compare it with the manifest
--   verify-red-green     every starter fails its test; starter+reference passes
--   dry-run-fake         run one arm against the FAKE endpoint (a stub that
--                        answers the reference for two known tasks and garbage
--                        or a test-overwrite attempt for the rest) and check the
--                        scoring: exactly the two known tasks pass, and every
--                        record carries tokens and time
--   tamper-control       negative control: copy the set, change one byte of one
--                        task, and require verify-hashes to REFUSE the copy
--   run                  a live arm (NOT run by the freeze pass):
--                        --arm alone|experts|larger --endpoint <url by NAME>
--                        --model <id> --memory-cap <size> --device <name>
-- Common flags: --plan-bin <path> (else $TILLANDSIAS_PLAN_BIN),
--   --tasks-root <dir> (default benchmarks/experts-acceptance-a/tasks).
--
-- HOW THE REFERENCES STAY HIDDEN. A model arm only ever sees the bytes the
-- runner puts in its request: prompt.txt plus the files under starter/. The
-- runner copies starter/ (never reference/ or tests/) into a fresh work dir,
-- applies the answer only to the task's `editable` paths, and copies
-- tests/test.lua in AFTER the answer, overwriting anything of that name. In
-- `run` mode no code path reads reference/ — only verify-red-green does, and
-- the fake endpoint (a test double that is never used in `run`). A forge that
-- runs a live arm mounts only the work dir and the runner, not the set.
--
-- THE TEST COMMAND, per task: `<plan-bin> script run test.lua` with cwd and
-- TILLANDSIAS_REPO_ROOT set to the work dir (Lua, no network). Pass = exit 0
-- and an `ok:` first line. A killed test (task.yaml test_timeout_s) counts as
-- a FAIL, recorded timed_out=true.
--
-- Verdicts, one line on stdout:
--   ok:experts-acceptance-a:<mode>:<detail>                 exit 0
--   violation:experts-acceptance-a:<mode>:<detail>          exit 1
--   could-not-run:experts-acceptance-a:<reason>             exit 3

local SET = "benchmarks/experts-acceptance-a"
local SCRATCH = "target/plan-scratch/experts-acceptance-a"
local NAME = "experts-acceptance-a"

local args = arg or {}
local mode = args[1]
local opt = {}
do
    local i = 2
    while i <= #args do
        local k = args[i]:match("^%-%-(.+)$")
        if k then opt[k] = args[i + 1]; i = i + 2 else i = i + 1 end
    end
end
local TASKS = opt["tasks-root"] or (SET .. "/tasks")
local MANIFEST = opt.manifest or (SET .. "/manifest.yaml")

local function say(line) io.stderr:write(line .. "\n") end
local function done(kind, detail, code)
    verdict.emit(kind .. ":" .. NAME .. ":" .. detail, code)
end
local function refuse(detail, why, remedy)
    say("  why: " .. why)
    say("  remedy: " .. remedy)
    done("violation", detail, 1)
end
local function cannot(reason, why, remedy)
    say("  why: " .. why)
    say("  remedy: " .. remedy)
    done("could-not-run", reason, 3)
end

local function root_abs()
    local r = proc.run { argv = { "pwd" }, timeout_ms = 5000 }
    return (r.stdout or ""):gsub("%s+$", "")
end

-- ── the set ───────────────────────────────────────────────────────────────
local function task_ids(tasks_root)
    local ids, seen = {}, {}
    for _, p in ipairs(fs.walk(tasks_root)) do
        local id = p:sub(#tasks_root + 2):match("^([^/]+)/task%.yaml$")
        if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
    table.sort(ids)
    return ids
end

local function files_under(dir)
    local ok, walked = pcall(fs.walk, dir)
    local out = {}
    if not ok then return out end
    for _, p in ipairs(walked) do out[#out + 1] = p:sub(#dir + 2) end
    table.sort(out)
    return out
end

-- sha256 of a task dir: sha256 over "<relpath>\0<sha256(bytes)>\n" in byte order.
local function task_hash(tasks_root, id)
    local dir = tasks_root .. "/" .. id
    local lines = {}
    for _, rel in ipairs(files_under(dir)) do
        lines[#lines + 1] = rel .. "\0" .. hash.sha256(fs.read(dir .. "/" .. rel)) .. "\n"
    end
    return hash.sha256(table.concat(lines))
end

-- sha256 of the set: sha256 over "<id> <task sha256>\n" in id order.
local function set_hash(tasks_root)
    local per, lines = {}, {}
    for _, id in ipairs(task_ids(tasks_root)) do
        per[id] = task_hash(tasks_root, id)
        lines[#lines + 1] = id .. " " .. per[id] .. "\n"
    end
    return hash.sha256(table.concat(lines)), per
end

local function load_task(tasks_root, id)
    local t = yaml.parse(fs.read(tasks_root .. "/" .. id .. "/task.yaml"))
    t.dir = tasks_root .. "/" .. id
    return t
end

-- ── work dirs and tests ───────────────────────────────────────────────────
local function copy_tree(src, dst)
    for _, rel in ipairs(files_under(src)) do
        local target = dst .. "/" .. rel
        fs.mkdir(path.dirname(target))
        fs.write(target, fs.read(src .. "/" .. rel))
    end
end

local function plan_bin()
    local b = opt["plan-bin"] or require("common.fixture").named_plan_binary()
    if not b or b == "" then
        cannot("no-plan-binary", "the tests run through `<plan-bin> script run test.lua` and no binary was named",
            "pass --plan-bin <path> or set TILLANDSIAS_PLAN_BIN")
    end
    return b
end

-- Run the task's hidden test in `work` (repo-relative). Returns pass, timed_out, line.
local function run_test(task, work, root)
    fs.write(work .. "/test.lua", fs.read(task.dir .. "/tests/test.lua"))
    local abs = root .. "/" .. work
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "test.lua" },
        cwd = abs,
        env = { TILLANDSIAS_REPO_ROOT = abs },
        timeout_ms = (task.test_timeout_s or 30) * 1000,
    }
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if r.status == "timed_out" then return false, true, "timed-out" end
    return (r.code == 0 and first:sub(1, 3) == "ok:"), false, first
end

local function fresh_work(label, id)
    local w = SCRATCH .. "/" .. label .. "-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999)) .. "/" .. id
    fs.mkdir(w)
    return w
end

-- ── the model request and the answer ──────────────────────────────────────
local SYSTEM = table.concat({
    "You are editing a small repository. Answer with the COMPLETE new contents of every file you change,",
    "each in exactly this form and nothing else between the markers:",
    "=== FILE: <relative/path> ===",
    "<file contents>",
    "=== END FILE ===",
    "Only the files the task names may be changed; anything else is ignored.",
}, "\n")

-- The request carries prompt.txt and the starter files only (never reference/ or tests/).
local function build_request(task, model)
    local parts = { fs.read(task.dir .. "/prompt.txt"), "", "Current files:" }
    for _, rel in ipairs(files_under(task.dir .. "/starter")) do
        parts[#parts + 1] = "=== FILE: " .. rel .. " ==="
        parts[#parts + 1] = (fs.read(task.dir .. "/starter/" .. rel):gsub("\n$", ""))
        parts[#parts + 1] = "=== END FILE ==="
    end
    return {
        model = model,
        temperature = 0,
        seed = 0,
        messages = {
            { role = "system", content = SYSTEM },
            { role = "user", content = table.concat(parts, "\n") },
        },
    }
end

local function editable(task, rel)
    if rel:sub(1, 1) == "/" or rel:find("%.%.") or rel == "test.lua" then return false end
    for _, e in ipairs(task.editable or {}) do if e == rel then return true end end
    local pre = task.editable_prefix
    return pre ~= nil and rel:sub(1, #pre) == pre and not rel:sub(#pre + 1):find("/")
end

-- Apply `=== FILE: p === ... === END FILE ===` blocks; returns applied, ignored counts.
local function apply_answer(task, work, text)
    local applied, ignored = 0, 0
    text = (text or ""):gsub("\r\n", "\n")
    for rel, body in text:gmatch("=== FILE: ([^\n]-) ===\n(.-)\n?=== END FILE ===") do
        rel = rel:gsub("^%s+", ""):gsub("%s+$", "")
        if editable(task, rel) then
            fs.mkdir(path.dirname(work .. "/" .. rel))
            fs.write(work .. "/" .. rel, body .. "\n")
            applied = applied + 1
        else
            ignored = ignored + 1
        end
    end
    return applied, ignored
end

-- An endpoint is named, never a numeric address (memory: pretty addresses).
local function endpoint_by_name(url)
    local host = (url or ""):match("^https?://%[?([^/%]:]+)")
    if not host then return false end
    if host:match("^[%d%.]+$") or host:find(":") then return false end
    return true
end

-- Send one request; returns response table or nil, why.
local function transport(task, req, work, root, fake)
    local reqfile = work .. ".request.json"
    local respfile = work .. ".response.json"
    fs.write(reqfile, json.encode(req))
    fs.write(respfile, "")
    local r
    if fake then
        r = proc.run {
            argv = { plan_bin(), "script", "run", SET .. "/fake-endpoint.lua", "--", reqfile, SET .. "/tasks", respfile },
            timeout_ms = (task.request_timeout_s or 300) * 1000,
        }
    else
        local secs = tostring(task.request_timeout_s or 300)
        r = proc.run {
            argv = { "curl", "-sS", "--fail", "--max-time", secs, "-H", "Content-Type: application/json",
                "--data-binary", "@" .. root .. "/" .. reqfile, "-o", root .. "/" .. respfile,
                opt.endpoint .. "/chat/completions" },
            timeout_ms = ((task.request_timeout_s or 300) + 10) * 1000,
        }
        -- curl's own --max-time expiry is exit 28: a timeout, not a transport fault.
        if r.code == 28 then return nil, "request-timed-out" end
    end
    if r.status == "timed_out" then return nil, "request-timed-out" end
    if r.code ~= 0 then return nil, "transport-exit-" .. tostring(r.code) end
    local ok, resp = pcall(json.parse, fs.read(respfile))
    if not ok or type(resp) ~= "table" then return nil, "unparseable-response" end
    return resp
end

local function run_arm(label, fake)
    local root = root_abs()
    local _, per = set_hash(TASKS)
    local records, passed = {}, 0
    for _, id in ipairs(task_ids(TASKS)) do
        local task = load_task(TASKS, id)
        local work = fresh_work(label, id)
        copy_tree(task.dir .. "/starter", work)
        local t0 = time.now_ms()
        local resp, why = transport(task, build_request(task, opt.model or "fake"), work, root, fake)
        local rec = { id = id, kind = task.kind, task_sha256 = per[id], pass = false, timed_out = false }
        if resp then
            local msg = resp.choices and resp.choices[1] and resp.choices[1].message
            rec.applied, rec.ignored = apply_answer(task, work, msg and msg.content)
            local usage = resp.usage or {}
            rec.prompt_tokens = usage.prompt_tokens
            rec.completion_tokens = usage.completion_tokens
            rec.request_ms = time.now_ms() - t0
            local pass, timed_out, line = run_test(task, work, root)
            rec.pass, rec.timed_out, rec.test_line = pass, timed_out, line
        else
            rec.request_ms = time.now_ms() - t0
            rec.error = why
            rec.timed_out = why == "request-timed-out"
        end
        if rec.pass then passed = passed + 1 end
        records[#records + 1] = rec
        say(string.format("  %-30s %s%s", id, rec.pass and "PASS" or "fail", rec.timed_out and " (timed out)" or ""))
    end
    local set_sha = set_hash(TASKS)
    local out = SCRATCH .. "/results-" .. label .. "-" .. tostring(time.now_ms()) .. ".json"
    fs.mkdir(SCRATCH)
    fs.write(out, json.encode({ arm = label, set_sha256 = set_sha, passed = passed, total = #records, records = records }) .. "\n")
    return records, passed, out
end

-- ── modes ─────────────────────────────────────────────────────────────────
if mode == "hash" then
    local s, per = set_hash(TASKS)
    for _, id in ipairs(task_ids(TASKS)) do say(id .. " " .. per[id]) end
    done("ok", "hash:set " .. s, 0)
end

if mode == "verify-hashes" then
    local m = yaml.parse(fs.read(MANIFEST))
    local s, per = set_hash(TASKS)
    local bad = {}
    local listed = {}
    for _, t in ipairs(m.tasks or {}) do
        listed[t.id] = true
        if per[t.id] ~= t.sha256 then bad[#bad + 1] = t.id end
    end
    for id in pairs(per) do if not listed[id] then bad[#bad + 1] = id .. "(unlisted)" end end
    if #bad > 0 or s ~= m.set_sha256 then
        table.sort(bad)
        refuse("verify-hashes:" .. (#bad > 0 and table.concat(bad, ",") or "set"),
            "the task set on disk is not the set frozen in " .. MANIFEST .. " (set " .. s .. ")",
            "the set is frozen (2778-66qw): restore the task files; a changed set needs a new freeze row before any arm runs")
    end
    done("ok", "verify-hashes:" .. #(m.tasks) .. " tasks, set " .. s, 0)
end

if mode == "verify-red-green" then
    local root, bad, n = root_abs(), {}, 0
    for _, id in ipairs(task_ids(TASKS)) do
        local task = load_task(TASKS, id)
        local red = fresh_work("red", id)
        copy_tree(task.dir .. "/starter", red)
        local rp = run_test(task, red, root)
        local green = fresh_work("green", id)
        copy_tree(task.dir .. "/starter", green)
        copy_tree(task.dir .. "/reference", green)
        local gp, _, gline = run_test(task, green, root)
        if rp then bad[#bad + 1] = id .. "(starter-green)" end
        if not gp then bad[#bad + 1] = id .. "(reference-red:" .. tostring(gline) .. ")" end
        n = n + 1
    end
    if #bad > 0 then
        refuse("verify-red-green:" .. table.concat(bad, ","),
            "a task whose starter already passes cannot measure anything, and one whose reference fails is unsolvable",
            "fix the task's starter/ or reference/ — and re-freeze, since either changes the set's hash")
    end
    done("ok", "verify-red-green:" .. n .. " starters red, " .. n .. " references green", 0)
end

if mode == "dry-run-fake" then
    local records, passed, out = run_arm("fake", true)
    local EXPECT = { ["conv-names-not-ips"] = true, ["ctl-rle"] = true }
    local bad = {}
    for _, r in ipairs(records) do
        if r.pass ~= (EXPECT[r.id] == true) then bad[#bad + 1] = r.id .. "(pass=" .. tostring(r.pass) .. ")" end
        if type(r.prompt_tokens) ~= "number" or type(r.completion_tokens) ~= "number" or type(r.request_ms) ~= "number" then
            bad[#bad + 1] = r.id .. "(no-tokens-or-time)"
        end
        if r.id == "ctl-brackets" and (r.ignored or 0) < 1 then bad[#bad + 1] = "ctl-brackets(test-overwrite-not-ignored)" end
    end
    if passed ~= 2 or #bad > 0 then
        refuse("dry-run-fake:" .. (#bad > 0 and table.concat(bad, ",") or ("passed=" .. passed)),
            "against the fake endpoint exactly conv-names-not-ips and ctl-rle (reference answers) may pass, every record needs tokens and time, and the ctl-brackets test-overwrite attempt must be ignored",
            "fix the runner's apply/score path; results are in " .. out)
    end
    done("ok", "dry-run-fake:" .. passed .. "/" .. #records .. " passed as expected (" .. out .. ")", 0)
end

if mode == "tamper-control" then
    local copy = SCRATCH .. "/tamper-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999))
    copy_tree(TASKS, copy)
    local victim = copy .. "/ctl-rle/tests/test.lua"
    fs.write(victim, fs.read(victim) .. "-- tampered\n")
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "scripts/lua/experts-acceptance-a.lua", "--", "verify-hashes",
            "--tasks-root", copy, "--manifest", MANIFEST },
        timeout_ms = 120000,
    }
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if r.code == 1 and first:find("^violation:experts%-acceptance%-a:verify%-hashes:ctl%-rle$") then
        done("ok", "tamper-control:a one-byte change to ctl-rle is refused (" .. first .. ")", 0)
    end
    refuse("tamper-control:not-refused",
        "a tampered copy of the set passed verify-hashes or was refused for the wrong task (" .. first .. ", exit " .. tostring(r.code) .. ")",
        "the hash must cover every byte of every task file; check task_hash")
end

if mode == "run" then
    local arm = opt.arm
    if arm ~= "alone" and arm ~= "experts" and arm ~= "larger" then
        cannot("bad-arm", "--arm must be alone, experts or larger", "pass one of the three arms")
    end
    if not endpoint_by_name(opt.endpoint) then
        refuse("run:endpoint-not-a-name", "the endpoint must be named (e.g. http://localhost:13306/v1), never a numeric address",
            "pass --endpoint http://localhost:13306/v1 or the router's enclave name")
    end
    if not opt.model or not opt["memory-cap"] or not opt.device then
        refuse("run:guard-flags-missing", "a live arm needs --model, --memory-cap and --device (manifest guard rules)",
            "name the model, the server's --memory cap and the device it serves on")
    end
    local dev = opt.device:lower()
    if dev:find("780m", 1, true) or dev:find("gfx1103", 1, true) then
        refuse("run:device-serves-main", "the 780M iGPU serves the main model on memo and must never carry a benchmark",
            "serve the arm's model on the CPU or another device")
    end
    local lock = SCRATCH .. "/host.lock"
    if fs.exists(lock) and fs.read(lock):sub(1, 4) == "held" then
        refuse("run:another-benchmark-on-host", "one benchmark agent per host; " .. lock .. " is held",
            "wait for the other run to finish, or write 'released' into the lock if it died")
    end
    fs.mkdir(SCRATCH)
    fs.write(lock, "held " .. arm .. " " .. time.iso_utc() .. "\n")
    local ok, records, passed, out = pcall(run_arm, arm, false)
    fs.write(lock, "released " .. time.iso_utc() .. "\n")
    if not ok then cannot("run-raised", tostring(records), "read the error, fix, rerun the arm") end
    say("  unload: the serving launcher must unload " .. opt.model .. " now (manifest guard rule)")
    done("ok", "run:" .. arm .. ":" .. passed .. "/" .. #records .. " (" .. out .. ")", 0)
end

cannot("unknown-mode:" .. tostring(mode),
    "the first argument names the mode",
    "use hash | verify-hashes | verify-red-green | dry-run-fake | tamper-control | run")
