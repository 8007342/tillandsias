#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1261-bn7v, order:1310-7apk, order:1458-8y85, order:2285-cbtf, spec:ci-release
-- @env TILLANDSIAS_FRAG_DIR TILLANDSIAS_ORIGIN_REF TILLANDSIAS_APPEND_FOLD_DEADLINE TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- check-append-vs-origin-fold.lua — refuse a push whose long-form field value
-- DROPS A LINE ORIGIN'S FOLD CARRIES. (Port of scripts/check-append-vs-origin-fold.sh,
-- order 2710-dr38; same verdicts, scopes and exit codes.)
--
-- THE DEFECT (1261-bn7v). `set-field --append`'s drops-lines guard (1151-td46)
-- compares against the fold THE WRITING HOST HOLDS. A host that has not fetched
-- a peer's newer append cannot see it, so the append passes the guard and,
-- because LWW is per FIELD, not per line, the peer's lines are deleted with no
-- conflict and no marker.
--
-- WHY IT COMPARES FOLDS AND NOT FRAGMENT TEXT. What lands is the FOLD of every
-- fragment, so this asks the ledger the same question twice: once in the
-- worktree (the fold this push produces) and once in an extraction of origin
-- (the fold that exists), and compares the answers. Only single-line keys are
-- read from fragments.
--
-- Verdicts:
--   ok:append-vs-origin:checked:<n>[:admitted-replace:<k>]
--   refused:append-drops-lines-vs-origin:<packet>:<field>[:replace-against-stale-fold]   (exit 1)
--   skip:append-vs-origin:<reason>
--   could-not-run:append-vs-origin:deadline:<n>s:checked=<k>   (exit 3)
--
-- SCOPE (1310-7apk, 2285-cbtf). Given fragment paths, only the pairs THOSE
-- fragments write are folded. `--all` folds the whole $FRAG_DIR. A bare run
-- narrows itself to pairs named by a fragment that DIFFERS from origin (new,
-- changed, or on origin and missing here), kept only where a fragment of this
-- tree names them; a differing plan file outside plan/index.d, plan/issues and
-- plan/evidence (neither of the last two is read by a fold),
-- a FRAG_DIR of its own, or a git that cannot answer, falls back to the whole
-- corpus. BOUND: past TILLANDSIAS_APPEND_FOLD_DEADLINE seconds (default 300) it
-- stops and answers could-not-run, exit 3, rather than hanging a push.
--
-- DELIBERATE REPLACE (1458-8y85): `set-field --replace` writes
-- `replaces_sha256:` on its status row; a drop is admitted only when that hash
-- equals ORIGIN's current fold of the field.
--
-- Usage: tillandsias-plan script run scripts/lua/check-append-vs-origin-fold.lua -- [--plan <bin>] [--all | fragment...]

-- No require(): the pre-push lane runs this from checkouts (and fixture
-- scratches) that carry only the checkers it calls, not lib/lua/common.
local function is_abs(p) return p:sub(1, 1) == "/" or p:find("^%a:[/\\]") ~= nil end
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
local function getenv(k) local v = env.get(k); if v == "" then return nil end return v end
local FRAG_DIR = getenv("TILLANDSIAS_FRAG_DIR") or "plan/index.d"
local TRUNK_REF = getenv("TILLANDSIAS_ORIGIN_REF") or "refs/remotes/origin/linux-next"
local DEADLINE = tonumber(getenv("TILLANDSIAS_APPEND_FOLD_DEADLINE") or "300") or 300

local args, PLAN = {}, nil
local i = 1
while arg[i] do
    if arg[i] == "--plan" and arg[i + 1] then PLAN = arg[i + 1]; i = i + 1
    else args[#args + 1] = arg[i] end
    i = i + 1
end
-- The plan binary: --plan (the lane passes its own), else TILLANDSIAS_PLAN_BIN,
-- else this checkout's release build. None is a skip, as the .sh's was.
if not PLAN or PLAN == "" then PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() end
if not PLAN or PLAN == "" then
    local rel = ROOT .. "/target/release/tillandsias-plan"
    if proc.run({ argv = { "test", "-x", rel }, timeout_ms = 10000 }).code == 0 then PLAN = rel end
end
if not PLAN or PLAN == "" then verdict.emit("skip:append-vs-origin:no-plan-binary", 0) end
if not is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end

-- The subcommand is what makes this checkable at all; a binary without it is a
-- skip and not a pass.
-- 2970-zb52: a first read of every fragment takes over a minute on some hosts, so a
-- slow one is could-not-run, never a skip and never "unset on origin".
local t0, checked, K = time.now_ms(), 0, nil
local function left_ms() return math.max(1, math.floor(DEADLINE * 1000 - (time.now_ms() - t0))) end
local function out_of_time()
    log.raw("  why: the fold comparison outlived its deadline, so this push was not judged; that is not a pass and not a drop")
    log.raw("  fix: retry the push; if it recurs, look for stacked pre-push hooks on this host (ps) or raise TILLANDSIAS_APPEND_FOLD_DEADLINE")
    if K then K.cleanup() end
    verdict.emit("could-not-run:append-vs-origin:deadline:" .. DEADLINE .. "s:checked=" .. checked, 3)
end
local probe = proc.run({ argv = { PLAN, "field-get", "9999-nosuch", "next_action" }, timeout_ms = math.max(left_ms(), 1000) })
if probe.status == "timed_out" then out_of_time() end
local po = (probe.stdout or "") .. (probe.stderr or "")
if not (po:find("unset:field-get", 1, true) or po:find("error:", 1, true)) then
    verdict.emit("skip:append-vs-origin:plan-binary-lacks-field-get", 0)
end

local function git(a)
    local argv = { "git" }
    for _, x in ipairs(a) do argv[#argv + 1] = x end
    local r = proc.run({ argv = argv, timeout_ms = 120000 })
    return r.code == 0, r.stdout or ""
end
if not git({ "rev-parse", "--verify", "--quiet", TRUNK_REF }) then
    verdict.emit("skip:append-vs-origin:no-origin-ref", 0)
end

-- LONG-FORM FIELDS ONLY: a scalar replaced wholesale is LWW working as designed.
local LONG = { next_action = 1, context = 1, notes = 1, title = 1, deliverable = 1,
    verifiable_closure = 1, unscoreable = 1, provenance = 1, progress_summary = 1 }

local given = {} -- origin's copies, read from git: path -> text
local function read(p)
    if given[p] then return given[p] end
    if is_abs(p) then
        local r = proc.run({ argv = { "cat", p }, timeout_ms = 30000 })
        if r.code == 0 then return r.stdout or "" end
        return nil
    end
    local ok, s = pcall(fs.read, p)
    if ok then return s end
    return nil
end
local function exists(p)
    if given[p] then return true end
    if is_abs(p) then return proc.run({ argv = { "test", "-f", p }, timeout_ms = 10000 }).code == 0 end
    return fs.exists(p)
end
local function yamls_in(dir)
    local r = proc.run({ argv = { "ls", "-1", dir }, timeout_ms = 30000 })
    local out = {}
    for n in (r.stdout or ""):gmatch("[^\n]+") do
        if n:sub(-5) == ".yaml" then out[#out + 1] = dir .. "/" .. n end
    end
    table.sort(out)
    return out
end

local sources, narrow, changed = {}, false, {}
if args[1] == "--all" then
    sources = yamls_in(FRAG_DIR)
elseif #args > 0 then
    for _, f in ipairs(args) do
        if f:sub(-5) == ".yaml" and exists(f) then sources[#sources + 1] = f end
    end
    if #sources == 0 then verdict.emit("ok:append-vs-origin:checked:0", 0) end
else
    sources = yamls_in(FRAG_DIR)
    if FRAG_DIR == "plan/index.d" then
        local ok1, differs = git({ "diff", "--name-only", "--no-renames", TRUNK_REF, "--", "plan" })
        local ok2, untracked = git({ "ls-files", "--others", "--", "plan" })
        if ok1 and ok2 then
            narrow = true
            for f in (differs .. "\n" .. untracked):gmatch("[^\n]+") do
                if f:sub(1, 11) == "plan/issues" or f:sub(1, 14) == "plan/evidence/" then
                elseif f:match("^plan/index%.d/.*%.yaml$") then changed[#changed + 1] = f
                elseif f:sub(1, 13) == "plan/index.d/" then
                else narrow = false end
            end
            if narrow and #changed == 0 then verdict.emit("ok:append-vs-origin:checked:0", 0) end
        end
    end
end

-- Origin's fold, as one index.yaml in the kit's scratch (fold-at, 2971-4pq2: the
-- first read of a freshly written fragment takes about 7 ms on some Windows hosts,
-- and there are thousands). A binary without fold-at gets origin's plan/ extracted
-- (git archive, then tar: no pipe).
-- Scratch under <root>/target/plan-scratch (target may not exist yet in a
-- fresh checkout); the runner's scratch API removes it without consent.
proc.run({ argv = { "mkdir", "-p", ROOT .. "/target" }, timeout_ms = 10000 })
if not scratch.root() then scratch.declare("target/plan-scratch") end
local LEAF = "append-vs-origin-" .. tostring(time.now_ms())
-- 2970-zb52: on Windows scratch.mkdir answers \\?\C:\x, which git cannot write to, and
-- Git's tar reads a C:/ path as a host. Either one made every run a skip.
local TMP = scratch.mkdir(LEAF)
local drv = TMP:match("^\\\\%?\\(%a:.*)$")
if drv then TMP = drv:gsub("\\", "/") end
K = { cleanup = function() pcall(scratch.rm, LEAF) end }
proc.run({ argv = { "mkdir", "-p", TMP .. "/plan" }, timeout_ms = 10000 })
local folded = proc.run({ argv = { PLAN, "fold-at", TRUNK_REF, TMP .. "/plan/index.yaml" }, cwd = ROOT, timeout_ms = left_ms() })
if folded.status == "timed_out" then out_of_time() end
if folded.code == 0 then
    -- the changed fragments' own text at origin, for the pairs they name
    local ask = {}
    for _, f in ipairs(changed) do ask[#ask + 1] = TRUNK_REF .. ":" .. f .. "\n" end
    local r = #ask > 0 and proc.run({ argv = { "git", "cat-file", "--batch" }, cwd = ROOT, stdin = table.concat(ask), capture_bytes = 67108864, timeout_ms = left_ms() })
    if r and not r.ok then
        K.cleanup()
        verdict.emit("could-not-run:append-vs-origin:cannot-read-origin", 3)
    end
    local s, at = r and r.stdout or "", 1
    for _, f in ipairs(r and changed or {}) do
        local stop = s:find("\n", at, true)
        local size = stop and tonumber(s:sub(at, stop - 1):match("^%x+ blob (%d+)$"))
        if size then given[TMP .. "/" .. f] = s:sub(stop + 1, stop + size) end
        at = (stop or #s) + 1 + (size and size + 1 or 0)
    end
end
local okA = folded.code == 0 or git({ "archive", "-o", TMP .. "/origin-plan.tar", TRUNK_REF, "plan/" })
if not okA or folded.code ~= 0 and proc.run({ argv = { "tar", "-x", "-f", "origin-plan.tar" }, cwd = TMP, timeout_ms = 120000 }).code ~= 0 then
    K.cleanup()
    verdict.emit("skip:append-vs-origin:cannot-extract-origin", 0)
end

if narrow then
    sources = {}
    for _, f in ipairs(changed) do
        if exists(f) then sources[#sources + 1] = f end
        -- Origin's copy too: a pair it named may be one this tree no longer does.
        if exists(TMP .. "/" .. f) then sources[#sources + 1] = TMP .. "/" .. f end
    end
end

-- The status: block's (packet_id, field[, replaces_sha256]) rows, reset per FILE
-- (the 864-hv2n lesson: state must not carry from one fragment into the next).
local function rows_of(files)
    local rows = {}
    for _, f in ipairs(files) do
        local in_s, pid, fld = false, "", ""
        for line in ((read(f) or "") .. "\n"):gmatch("([^\n]*)\n") do
            if line:match("^status:%s*$") then in_s, pid, fld = true, "", ""
            elseif line:match("^[a-z_]+:%s*$") then in_s, pid, fld = false, "", ""
            elseif in_s and line:match("^  %- packet_id:") then pid = line:match("^  %- packet_id:%s*(%S*)") or ""; fld = ""
            elseif in_s and line:match("^    field:") then
                fld = line:match("^    field:%s*(%S*)") or ""
                if pid ~= "" then rows[#rows + 1] = { pid = pid, field = fld } end
            elseif in_s and line:match("^    replaces_sha256:") then
                local v = (line:match("^    replaces_sha256:%s*(%S*)") or ""):gsub('"', "")
                if pid ~= "" and fld ~= "" then rows[#rows + 1] = { pid = pid, field = fld, ack = v } end
            end
        end
    end
    return rows
end
local function pair_set(rows)
    local set, list = {}, {}
    for _, r in ipairs(rows) do
        if not r.ack then
            local k = r.pid .. "\t" .. r.field
            if not set[k] then set[k] = true; list[#list + 1] = k end
        end
    end
    table.sort(list)
    return set, list
end

if #sources == 0 then K.cleanup(); verdict.emit("ok:append-vs-origin:checked:0", 0) end
local src_rows = rows_of(sources)
local _, pairs_list = pair_set(src_rows)
if narrow and #pairs_list > 0 then
    local here = pair_set(rows_of(yamls_in(FRAG_DIR)))
    local kept = {}
    for _, k in ipairs(pairs_list) do if here[k] then kept[#kept + 1] = k end end
    pairs_list = kept
end
if #pairs_list == 0 then K.cleanup(); verdict.emit("ok:append-vs-origin:checked:0", 0) end

local acks = {}
for _, r in ipairs(src_rows) do
    if r.ack then
        local k = r.pid .. "\t" .. r.field
        if not acks[k] then acks[k] = r.ack end
    end
end

local function field_get(cwd, pid, field)
    local r = proc.run({ argv = { PLAN, "field-get", pid, field }, cwd = cwd, timeout_ms = left_ms() })
    if r.status == "timed_out" then out_of_time() end
    if r.code ~= 0 then return nil end
    return ((r.stdout or ""):gsub("\n+$", ""))
end

local admitted, refusals = 0, {}
for _, k in ipairs(pairs_list) do
    local pid, field = k:match("^([^\t]+)\t(.+)$")
    if (time.now_ms() - t0) / 1000 >= DEADLINE then
        for _, r in ipairs(refusals) do out.line(r) end
        out_of_time()
    end
    if LONG[field] then
        -- Origin's fold; non-zero means UNSET on origin: nothing to drop (1260-2qgi).
        local origin_val = field_get(TMP, pid, field)
        local local_val = origin_val and field_get(ROOT, pid, field)
        if origin_val and local_val then
            checked = checked + 1
            local have = {}
            for l in (local_val .. "\n"):gmatch("([^\n]*)\n") do have[l] = true end
            local dropped = {}
            for l in (origin_val .. "\n"):gmatch("([^\n]*)\n") do
                if l:gsub(" ", "") ~= "" and not have[l] then dropped[#dropped + 1] = l end
            end
            if #dropped > 0 then
                local ack = acks[k]
                if ack and ack ~= "" then
                    local h = proc.run({ argv = { PLAN, "hash", "sha256", "-" }, stdin = origin_val, timeout_ms = 30000 })
                    local origin_sha = text.trim(h.stdout or "")
                    if origin_sha ~= "" and ack == origin_sha then
                        admitted = admitted + 1
                        log.raw("  admitted: " .. pid .. "." .. field .. " — a deliberate --replace of exactly origin's current value (replaces_sha256 matches; 1458-8y85)")
                    else
                        refusals[#refusals + 1] = "refused:append-drops-lines-vs-origin:" .. pid .. ":" .. field .. ":replace-against-stale-fold"
                        log.raw("  This push's --replace of " .. pid .. "." .. field .. " acknowledged a value origin no longer holds:")
                        log.raw("    acknowledged: " .. ack)
                        log.raw("    origin now:   " .. (origin_sha ~= "" and origin_sha or "<could not hash>"))
                        log.raw("  REMEDY: git fetch origin, re-read the field (someone appended to it), and redo the --replace on top of it.")
                    end
                else
                    refusals[#refusals + 1] = "refused:append-drops-lines-vs-origin:" .. pid .. ":" .. field
                    log.raw("  This push's fold of " .. pid .. "." .. field .. " DROPS " .. #dropped .. " line(s) that origin carries.")
                    for j = 1, math.min(10, #dropped) do log.raw("    would drop: " .. dropped[j]) end
                    -- NAME THE FRAGMENT ON ORIGIN, so the remedy is mechanical.
                    local _, hit = git({ "grep", "-lF", "-e", dropped[1], TRUNK_REF, "--", FRAG_DIR })
                    hit = hit:match("^[^\n]+")
                    if hit then log.raw("  origin carries it in: " .. hit:sub(#TRUNK_REF + 2)) end
                    log.raw("  REMEDY: git fetch origin, re-read the field, and rebuild your value on top of it.")
                    log.raw("  Your --append was written against a fold that never had those lines, so the")
                    log.raw("  1151-td46 drop guard had nothing to compare them with (1261-bn7v).")
                end
            end
        end
    end
end

K.cleanup()
if #refusals > 0 then
    for j = 1, #refusals - 1 do out.line(refusals[j]) end
    verdict.emit(refusals[#refusals], 1)
end
if admitted > 0 then
    verdict.emit("ok:append-vs-origin:checked:" .. checked .. ":admitted-replace:" .. admitted, 0)
end
verdict.emit("ok:append-vs-origin:checked:" .. checked, 0)
