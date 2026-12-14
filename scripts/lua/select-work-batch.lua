#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2789-ecby, order:707-3x9d, order:1034-whsp, order:1199-aw6m, order:847-wgy4, order:1437-vdz5
-- @env PATH HOME TMPDIR CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_MODEL_TIER TILLANDSIAS_CYCLE_BUDGET TILLANDSIAS_HOST_KIND TILLANDSIAS_LITMUS_STEP TILLANDSIAS_WORKSTATION TILLANDSIAS_CAP_HOSTS TILLANDSIAS_HOST_TIER TILLANDSIAS_TIER_TAGS TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_HOST_CAPS TILLANDSIAS_HOST_ACCELS TILLANDSIAS_HOST_ACCELS_PRESENT TILLANDSIAS_ROUTE_ROT TILLANDSIAS_AGENT TILLANDSIAS_XBRANCH_CHECK
--
-- select-work-batch.lua <role> [--budget N] [--release R] [--seed S] [--topk K]
--                       [--tier local|haiku|sonnet|opus] [--tier-any]
--
-- The batch selector every worker cycle runs (triage R9). Ported from
-- scripts/select-work-batch.sh (2789-ecby); stage 2 (2792-7j8a) moved every
-- caller here and deleted the .sh. scripts/lua/test-select-work-batch.lua holds
-- the .sh's recorded answers on twelve worlds, and this file must still give them.
-- The design rationale (minimax epic scoring, score-weighted entropy, host
-- routing, the tier and capability gates, cross-branch claims, host-scoped rows)
-- is methodology/distributed-work.yaml -> cycle_batch_triage, and the .sh's
-- long comments, which every block below names, are at `git show
-- 9f516735e:scripts/select-work-batch.sh`.
--
-- What changed on purpose:
--   * no awk, jq or embedded shell: the select-rows tables are parsed here.
--   * every sort is byte order. The .sh sorted three tables (the urgent pick,
--     the harness pick, the cross-branch candidates) in the CALLER'S locale, so
--     two hosts could order equal-rank rows differently (the fixture's arm 13
--     records that difference).
--   * the last stdout line is a verdict, ok:select-work-batch:size=<n>, which
--     the script runner requires. Every line above it is the .sh's output.
--
-- Output, refusals and exit codes are otherwise the .sh's: refused:<class>:...
-- on stdout with why/remedy on stderr, exit 1.

local ROLE = arg and arg[1] or ""

local function afford(why, remedy)
    log.raw("  why: " .. why .. "\n  remedy: " .. remedy)
end
local function refuse(line, why, remedy)
    if why then afford(why, remedy) end
    verdict.emit(line, 1)
end

-- ── arguments (.sh: the while/case loop) ──────────────────────────────────────
local BUDGET, RELEASE, SEED, SEED_EXPLICIT, TOPK = "", "", "", false, "3"
local MODEL_TIER = env.get("TILLANDSIAS_MODEL_TIER") or ""
local TIER_ANY = false
do
    local i = 2
    local function val(a, name)
        if a == name then i = i + 1; return arg[i] or "" end
        return a:sub(#name + 2)
    end
    while arg[i] do
        local a = arg[i]
        if a == "--budget" or a:find("^%-%-budget=") then BUDGET = val(a, "--budget")
        elseif a == "--release" or a:find("^%-%-release=") then RELEASE = val(a, "--release")
        elseif a == "--seed" or a:find("^%-%-seed=") then SEED = val(a, "--seed"); SEED_EXPLICIT = true
        elseif a == "--topk" or a:find("^%-%-topk=") then TOPK = val(a, "--topk")
        elseif a == "--tier" or a:find("^%-%-tier=") then MODEL_TIER = val(a, "--tier")
        elseif a == "--tier-any" then TIER_ANY = true
        else
            refuse("refused:bad-role:unknown argument " .. a,
                "this script takes the role as its first argument, then only --budget, --release, --seed, --topk, --tier and --tier-any",
                "put the role first (select-work-batch.sh linux --budget 4) and drop or correct the argument")
        end
        i = i + 1
    end
end
if not (ROLE == "linux" or ROLE == "macos" or ROLE == "windows" or ROLE == "any") then
    refuse("refused:bad-role:" .. (ROLE ~= "" and ROLE or "<empty>") .. " (want linux|macos|windows|any)",
        "the role, the first argument, decides which packets are claimable here and must name a platform lane",
        "pass linux, macos, windows or any as the first argument (scripts/derive-host-identity.sh reports this host's lane)")
end

-- ── budget ────────────────────────────────────────────────────────────────────
if BUDGET == "" then
    if (env.get("TILLANDSIAS_CYCLE_BUDGET") or "") ~= "" then BUDGET = env.get("TILLANDSIAS_CYCLE_BUDGET")
    elseif env.get("TILLANDSIAS_HOST_KIND") == "forge" then
        BUDGET = ((env.get("TILLANDSIAS_LITMUS_STEP") or "") ~= "") and "1" or "4"
    else BUDGET = "10" end
end
if not BUDGET:match("^%d+$") then
    refuse("refused:bad-role:budget must be a positive integer",
        "the budget is the number of packets one cycle may take, so it must be a whole number",
        "pass --budget N with N >= 1, or unset TILLANDSIAS_CYCLE_BUDGET to take the default")
end
BUDGET = tonumber(BUDGET)
if BUDGET < 1 then
    refuse("refused:bad-role:budget must be >= 1", "a budget of 0 would select nothing and report it as a batch", "pass --budget N with N >= 1")
end
TOPK = tonumber(TOPK) or 3

-- ── helpers ───────────────────────────────────────────────────────────────────
local function run(argv, extra)
    local spec = { argv = argv, timeout_ms = 300000 }
    for k, v in pairs(extra or {}) do spec[k] = v end
    return proc.run(spec)
end
local function nonempty_lines(s)
    local out = {}
    for _, l in ipairs(text.lines(s or "")) do if l ~= "" then out[#out + 1] = l end end
    return out
end
local function fields(line)
    local f = {}
    for x in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
    return f
end
local function join(t) return table.concat(t, "\n") end
local function order_num(o) return tonumber((o or ""):match("^%d+") or "") or 0 end
local function first_err_line(s)
    for _, l in ipairs(text.lines((s or ""):gsub("\r", ""))) do if l ~= "" then return l end end
    return ""
end

-- POSIX cksum (CRC-32, MSB first, the length appended), as `cksum` prints it.
local CRC = {}
for i = 0, 255 do
    local c = i << 24
    for _ = 1, 8 do
        if c & 0x80000000 ~= 0 then c = ((c << 1) ~ 0x04C11DB7) & 0xFFFFFFFF else c = (c << 1) & 0xFFFFFFFF end
    end
    CRC[i] = c
end
local function cksum(s)
    local c = 0
    local function byte(b) c = ((c << 8) & 0xFFFFFFFF) ~ CRC[((c >> 24) ~ b) & 0xFF] end
    for i = 1, #s do byte(s:byte(i)) end
    local n = #s
    while n > 0 do byte(n & 0xFF); n = n >> 8 end
    return (~c) & 0xFFFFFFFF
end

-- ── the plan binary (.sh: plan-binary-probe.sh) ───────────────────────────────
local ROOT = text.trim(run({ "git", "rev-parse", "--show-toplevel" }).stdout or "")
if ROOT == "" then ROOT = "." end
local function runs(c)
    if not c or c == "" then return false end
    return run({ c, "capabilities" }, { timeout_ms = 60000 }).ok == true
end
local function resolve_plan(allow_override)
    if allow_override then
        local o = env.get("TILLANDSIAS_PLAN_BIN") or ""
        if o ~= "" then return run({ "test", "-f", o }).ok and o or nil, true end
    end
    local ctd = env.get("CARGO_TARGET_DIR") or ""
    if ctd ~= "" and ctd:sub(1, 1) ~= "/" and not ctd:find("^%a:") then ctd = ROOT .. "/" .. ctd end
    local cands = {}
    if ctd ~= "" then cands[#cands + 1] = ctd .. "/release/tillandsias-plan" end
    cands[#cands + 1] = ROOT .. "/target/release/tillandsias-plan"
    -- the runner build.sh's _run_lua_decider hands down (1570-mxcg), never a bare
    -- PATH name: a stale ~/.local/bin copy evicted #2353 (2815-heta)
    cands[#cands + 1] = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
    if ctd ~= "" then cands[#cands + 1] = ctd .. "/debug/tillandsias-plan" end
    cands[#cands + 1] = ROOT .. "/target/debug/tillandsias-plan"
    for _, c in ipairs(cands) do
        if c ~= "" and runs(c) then return c, false end
    end
    return nil, false
end
local PLAN, explicit = resolve_plan(true)
if not PLAN then
    if explicit then
        refuse("refused:no-plan-binary:TILLANDSIAS_PLAN_BIN=" .. env.get("TILLANDSIAS_PLAN_BIN") .. " did not run",
            "the binary TILLANDSIAS_PLAN_BIN names did not run, and an explicit override is never replaced by a search",
            "point TILLANDSIAS_PLAN_BIN at a tillandsias-plan that runs, or unset it to use the checkout's own")
    end
    refuse("refused:no-plan-binary:build with cargo build --release -p tillandsias-plan",
        "every query here goes through tillandsias-plan and none could be found that runs",
        "build it in this checkout: cargo build --release -p tillandsias-plan (target/release/tillandsias-plan)")
end
local function plan(...) return run({ PLAN, ... }, { cwd = ROOT }) end

-- ── release, seed, host ───────────────────────────────────────────────────────
if RELEASE == "" then
    local o = plan("next", ROLE, "--limit", "1").stdout or ""
    RELEASE = o:match("in desired_release '([^']*)'") or ""
end
local REL = (RELEASE ~= "") and { "--release", RELEASE } or {}
local function select_rows(extra)
    local argv = { PLAN, "select-rows", "--status", "ready", "--claimable-by", ROLE }
    for _, x in ipairs(extra) do argv[#argv + 1] = x end
    return run(argv, { cwd = ROOT })
end
local function with_rel(t)
    local out = {}
    for _, x in ipairs(REL) do out[#out + 1] = x end
    for _, x in ipairs(t) do out[#out + 1] = x end
    return out
end

-- YYYYMMDD in UTC, as `date -u +%Y%m%d`: the first eight digits of the ISO stamp, whichever spelling it uses
local TODAY = (time.iso_utc():gsub("%D", "")):sub(1, 8)
if SEED == "" then
    local id = ""
    local d = ROOT .. "/scripts/derive-host-identity.sh"
    if run({ "test", "-x", d }).ok then id = text.trim(run({ d }).stdout or "") end
    if id ~= "" then SEED = id .. "-" .. TODAY
    else
        local h = text.trim(run({ "hostname", "-s" }).stdout or "")
        SEED = (h ~= "" and h or "host") .. "-" .. TODAY
        log.raw("note: derive-host-identity.sh unavailable — seeding by hostname, which COLLIDES across same-named hosts")
    end
end

-- tillandsias_agent_workstation: TILLANDSIAS_WORKSTATION, else the node name, short, lower-cased
local HOST_NAME = env.get("TILLANDSIAS_WORKSTATION") or ""
if HOST_NAME == "" then HOST_NAME = text.trim(run({ "uname", "-n" }).stdout or "") end
HOST_NAME = (HOST_NAME:match("^[^.]*") or ""):lower()

local CAP_HOSTS = env.get("TILLANDSIAS_CAP_HOSTS")
if CAP_HOSTS == nil then CAP_HOSTS = plan("capability-matrix", "--hosts").stdout or "" end
local MY_CAP_LINE = ""
if HOST_NAME ~= "" then
    for _, l in ipairs(text.lines(CAP_HOSTS)) do
        if fields(l)[1] == HOST_NAME then MY_CAP_LINE = l; break end
    end
end

local HOST_TIER = env.get("TILLANDSIAS_HOST_TIER") or ""
if HOST_TIER == "" then
    local phys = 0
    local ci = run({ "cat", "/proc/cpuinfo" })
    if ci.ok then
        local p, seen, n = "", {}, 0
        for _, l in ipairs(text.lines(ci.stdout or "")) do
            if l:find("^physical id") then p = l:match(":(.*)$") or "" end
            if l:find("^core id") then
                local k = p .. ":" .. (l:match(":(.*)$") or "")
                if not seen[k] then seen[k] = true; n = n + 1 end
            end
        end
        phys = n
    end
    if phys == 0 then
        local s = run({ "sysctl", "-n", "hw.physicalcpu" })
        if not s.ok then s = run({ "getconf", "_NPROCESSORS_ONLN" }) end
        phys = tonumber(text.trim(s.stdout or "")) or 0
    end
    HOST_TIER = (phys >= 1 and phys <= 4) and "low-end" or "general"
end
local TIER_TAGS = env.get("TILLANDSIAS_TIER_TAGS") or "low-end"

-- ── the claimable set ─────────────────────────────────────────────────────────
local r0 = select_rows(with_rel({ "--limit", "400" }))
if not r0.ok then
    local reason = first_err_line(r0.stderr)
    if reason:find("unknown query", 1, true) or reason:find("unknown.*select%-rows") or reason:find("usage:", 1, true) then
        refuse("refused:stale-plan-binary:" .. PLAN .. " does not support select-rows, which this script requires (" .. reason .. "); rebuild with cargo build --release -p tillandsias-plan",
            "the plan binary is older than the select-rows query this script is built on", "rebuild it from this checkout: cargo build --release -p tillandsias-plan")
    end
    refuse("refused:query-failed:" .. PLAN .. " select-rows exited " .. tostring(r0.code) .. ": " .. (reason ~= "" and reason or "<no stderr>"),
        "the select-rows query failed, so no claimable set is known and nothing is guessed",
        "read the quoted stderr; run the same select-rows by hand to reproduce, then fix the plan tree or the binary it names")
end
local rows = nonempty_lines(r0.stdout)
if #rows == 0 then
    local caps = plan("capabilities").stdout or ""
    local declares = false
    for _, l in ipairs(text.lines(caps)) do if l == "select-rows" then declares = true end end
    if not declares then
        refuse("refused:stale-plan-binary:" .. PLAN .. " does not declare select-rows; rebuild with cargo build --release -p tillandsias-plan",
            "the plan binary does not declare select-rows, so an empty answer could be its age, not an empty queue", "rebuild it from this checkout: cargo build --release -p tillandsias-plan")
    end
    refuse("refused:no-eligible-work:no ready packet for role " .. ROLE .. " is claimable, dependency-clear, and unleased",
        "no ready packet for this role is claimable, dependency-clear and unleased on this tree",
        "check tillandsias-plan next <role> and blocked-by for what is holding the queue, release an expired claim, or file the work")
end

-- drop every row whose packet id (column 4) is in `pool`; returns the number dropped
local function drop_by_pid(pool)
    local drop = {}
    for _, l in ipairs(pool) do drop[fields(l)[4] or ""] = true end
    local kept = {}
    for _, l in ipairs(rows) do if not drop[fields(l)[4] or ""] then kept[#kept + 1] = l end end
    local n = #rows - #kept
    rows = kept
    return n
end
local function query_or_refuse(extra, label, why, remedy)
    local r = select_rows(extra)
    if not r.ok then
        local reason = first_err_line(r.stderr)
        refuse("refused:query-failed:" .. PLAN .. " select-rows " .. label .. " exited " .. tostring(r.code) .. ": " .. (reason ~= "" and reason or "<no stderr>"), why, remedy)
    end
    return nonempty_lines(r.stdout)
end

-- ── the low-end tier gate (847-wgy4) ──────────────────────────────────────────
local TIER_FILTERED, TIER_POOL = 0, {}
for tag in TIER_TAGS:gmatch("%S+") do
    local t = query_or_refuse({ "--tag", tag, "--limit", "400" }, "--tag " .. tag,
        "the tier-tagged query failed, and the low-end tier gate refuses rather than fall back to the general queue",
        "read the quoted stderr and reproduce the select-rows --tag call by hand; fix the plan tree or rebuild the binary")
    if HOST_TIER == "low-end" then
        for _, l in ipairs(t) do TIER_POOL[#TIER_POOL + 1] = l end
    elseif #t > 0 then
        TIER_FILTERED = TIER_FILTERED + drop_by_pid(t)
    end
end
local ROUTING_ROWS = rows
if HOST_TIER == "low-end" then
    local seen, kept = {}, {}
    for _, l in ipairs(TIER_POOL) do
        local f = fields(l)
        if #f >= 4 and not seen[f[4]] then seen[f[4]] = true; kept[#kept + 1] = l end
    end
    rows = kept
    if #rows == 0 then
        refuse("refused:no-tier-work:this is a low-end host (tier gate, 847-wgy4) and no ready packet tagged [" .. TIER_TAGS .. "] is claimable by role " .. ROLE .. " — the mandate forbids the general queue; file or free tier work rather than draining generally",
            "a low-end host takes only tier-tagged work (847-wgy4), and none of it is claimable now",
            "file or free a packet tagged for this tier, or run on a host outside the low-end tier")
    end
end
if #rows == 0 then
    refuse("refused:no-eligible-work:every ready packet claimable by role " .. ROLE .. " is tier-reserved for the low-end floor (tier_filtered=" .. TIER_FILTERED .. ")",
        "every claimable packet is reserved for the low-end floor and this host is not on it",
        "leave them to a low-end host, or file work for this host's tier")
end

-- ── the model tier (1437-vdz5) ────────────────────────────────────────────────
local TIER_NOTE = ""
if not TIER_ANY and MODEL_TIER ~= "" then
    if not (MODEL_TIER == "local" or MODEL_TIER == "haiku" or MODEL_TIER == "sonnet" or MODEL_TIER == "opus") then
        -- affordance-ok: the refusal text names the cure inline (want local|haiku|sonnet|opus).
        refuse("refused:bad-role:unknown model tier " .. MODEL_TIER .. " (want local|haiku|sonnet|opus)")
    end
    local effective, demoted = MODEL_TIER, ""
    if MODEL_TIER == "local" then
        local ep = env.get("TILLANDSIAS_INFERENCE_ENDPOINT") or ""
        if ep == "" or not run({ "curl", "-fsS", "-m", "3", ep .. "/api/version" }, { timeout_ms = 10000 }).ok then
            effective, demoted = "haiku", "local"
        end
    end
    local ladder = ({ ["local"] = { "local" }, haiku = { "haiku", "local" }, sonnet = { "sonnet", "haiku", "local" },
                      opus = { "opus", "sonnet", "haiku", "local" } })[effective]
    local fallback, picked = 0, nil
    for _, t in ipairs(ladder) do
        local r = select_rows(with_rel({ "--implementer-tier", t, "--limit", "400" }))
        if not r.ok then
            local reason = first_err_line(r.stderr)
            -- affordance-ok: same query-failed shape as the main query; the stderr reason is quoted.
            verdict.emit("refused:query-failed:" .. PLAN .. " select-rows --implementer-tier " .. t .. " exited " .. tostring(r.code) .. ": " .. (reason ~= "" and reason or "<no stderr>"), 1)
        end
        local ok = {}
        for _, l in ipairs(text.lines(r.stdout or "")) do
            local o = fields(l)[3]
            if o and o ~= "" then ok[o] = true end
        end
        local kept = {}
        for _, l in ipairs(rows) do
            local f = fields(l)
            if #f >= 4 and ok[f[3]] then kept[#kept + 1] = l end
        end
        if #kept > 0 then rows = kept; picked = t; break end
        fallback = fallback + 1
    end
    if not picked then
        -- affordance-ok: the refusal text names why (empty tier pool); the cure is filing or freeing tier work, or a higher --tier.
        verdict.emit("refused:no-tier-work:model-tier=" .. MODEL_TIER .. " — no ready packet at or below that tier is claimable by role " .. ROLE .. "; never the general queue", 1)
    end
    TIER_NOTE = " tier=" .. effective .. " tier_fallback=" .. fallback .. (demoted ~= "" and (" tier_demoted=" .. demoted) or "")
end

-- ── tool capabilities ─────────────────────────────────────────────────────────
local TOOL_CAP_TAGS = { "nix" }
local function host_has_tool(tool)
    if tool == "nix" then
        -- native-argv: nix-toolbox.sh is a bash tool; Linux and macOS hosts only
        return run({ "bash", ROOT .. "/scripts/nix-toolbox.sh", "capability" }).ok == true
    end
    return false -- TOOL_CAP_TAGS names only nix today
end
local HOST_CAPS
if env.get("TILLANDSIAS_HOST_CAPS") ~= nil then HOST_CAPS = " " .. env.get("TILLANDSIAS_HOST_CAPS") .. " "
else
    HOST_CAPS = " "
    for _, t in ipairs(TOOL_CAP_TAGS) do if host_has_tool(t) then HOST_CAPS = HOST_CAPS .. t .. " " end end
end
local CAPS_FILTERED = 0
for _, tool in ipairs(TOOL_CAP_TAGS) do
    if not HOST_CAPS:find(" " .. tool .. " ", 1, true) then
        local c = query_or_refuse(with_rel({ "--tag", tool, "--limit", "400" }), "--tag " .. tool,
            "the capability query failed, and skipping it would hand tool-gated work to a host that cannot run it",
            "read the quoted stderr and reproduce the select-rows --tag call by hand; fix the plan tree or rebuild the binary")
        if #c > 0 then CAPS_FILTERED = CAPS_FILTERED + drop_by_pid(c) end
    end
end
if #rows == 0 then
    refuse("refused:no-eligible-work:every ready packet claimable by role " .. ROLE .. " needs a tool this host lacks (caps_filtered=" .. CAPS_FILTERED .. "; install the tool or declare TILLANDSIAS_HOST_CAPS)",
        "every claimable packet needs a tool this host does not have",
        "install the tool, or declare it in TILLANDSIAS_HOST_CAPS when the host already has it")
end

-- ── accelerators ──────────────────────────────────────────────────────────────
local ACCEL_CAP_TAGS = { "cuda", "rocm", "npu", "metal" }
local ACCEL_FILTERED, ACCEL_FILTERED_TAGS, ACCEL_BRINGUP_TAGS = 0, "", ""
local function comma(acc, x) return acc .. (acc ~= "" and "," or "") .. x end
if env.get("TILLANDSIAS_HOST_ACCELS") ~= nil or MY_CAP_LINE ~= "" then
    local HOST_ACCELS, PRESENT
    if env.get("TILLANDSIAS_HOST_ACCELS") ~= nil then
        HOST_ACCELS = " " .. env.get("TILLANDSIAS_HOST_ACCELS") .. " "
        PRESENT = env.get("TILLANDSIAS_HOST_ACCELS_PRESENT") ~= nil and (" " .. env.get("TILLANDSIAS_HOST_ACCELS_PRESENT") .. " ") or HOST_ACCELS
    else
        HOST_ACCELS, PRESENT = " ", " "
        local a = fields(MY_CAP_LINE)[3] or ""
        if a:find("gpu:nvidia:usable", 1, true) then HOST_ACCELS = HOST_ACCELS .. "cuda " end
        if a:find("gpu:amd:usable", 1, true) then HOST_ACCELS = HOST_ACCELS .. "rocm " end
        if a:find("npu:[^\t]*:usable") then HOST_ACCELS = HOST_ACCELS .. "npu " end
        if a:find("gpu:apple:usable", 1, true) then HOST_ACCELS = HOST_ACCELS .. "metal " end
        if a:find("gpu:nvidia:", 1, true) then PRESENT = PRESENT .. "cuda " end
        if a:find("gpu:amd:", 1, true) then PRESENT = PRESENT .. "rocm " end
        if a:find("npu:", 1, true) then PRESENT = PRESENT .. "npu " end
        if a:find("gpu:apple:", 1, true) then PRESENT = PRESENT .. "metal " end
    end
    for _, accel in ipairs(ACCEL_CAP_TAGS) do
        if HOST_ACCELS:find(" " .. accel .. " ", 1, true) then
            -- usable: nothing to drop
        elseif PRESENT:find(" " .. accel .. " ", 1, true) then
            ACCEL_BRINGUP_TAGS = comma(ACCEL_BRINGUP_TAGS, accel)
        else
            local c = query_or_refuse(with_rel({ "--tag", accel, "--limit", "400" }), "--tag " .. accel,
                "the accelerator query failed, and skipping it would hand GPU-gated work to a host that cannot run it",
                "read the quoted stderr and reproduce the select-rows --tag call by hand; fix the plan tree or rebuild the binary")
            if #c > 0 then
                local n = drop_by_pid(c)
                ACCEL_FILTERED = ACCEL_FILTERED + n
                if n > 0 then ACCEL_FILTERED_TAGS = comma(ACCEL_FILTERED_TAGS, accel .. ":" .. n) end
            end
        end
    end
end
if #rows == 0 then
    refuse("refused:no-eligible-work:every ready packet claimable by role " .. ROLE .. " needs an accelerator this host lacks (accel_filtered=" .. ACCEL_FILTERED .. "(" .. ACCEL_FILTERED_TAGS .. "))",
        "every claimable packet needs an accelerator this host does not have",
        "leave them to a host with that accelerator, or correct the host's accelerator probe if it has one")
end

-- ── epic scoring (.sh: _score_epics) ──────────────────────────────────────────
local depcounts = {}
do
    local argv = { PLAN, "blocking-counts" }
    for _, x in ipairs(with_rel({ "--limit", "400" })) do argv[#argv + 1] = x end
    for _, l in ipairs(text.lines(run(argv, { cwd = ROOT }).stdout or "")) do
        local f = fields(l)
        if f[1] and f[1] ~= "" then depcounts[f[1]] = tonumber(f[2] or "") or 0 end
    end
end
local eligible, ungrouped, epic_set, epics = #rows, 0, {}, 0
for _, l in ipairs(rows) do
    local e = fields(l)[2]
    if e == "UNGROUPED" then ungrouped = ungrouped + 1
    elseif not epic_set[e] then epic_set[e] = true; epics = epics + 1 end
end
local grouped = eligible - ungrouped
local release = fields(rows[1])[6] or ""
local maxorder = 0
for _, l in ipairs(rows) do local o = order_num(fields(l)[3]); if o > maxorder then maxorder = o end end

local U = { [0] = 3.0, 2.0, 1.0, 0.5, 0.4, 0.25, 0.1 }
local function score_epics(rs)
    local best, cnt, oldest, block, list = {}, {}, {}, {}, {}
    for _, l in ipairs(rs) do
        local f = fields(l)
        local e, rank, pid, ord = f[2], tonumber(f[1]) or 0, f[4], order_num(f[3])
        if e then
            if not cnt[e] then cnt[e] = 0; block[e] = 0; list[#list + 1] = e end
            if rank < 99 and (best[e] == nil or rank < best[e]) then best[e] = rank end
            if oldest[e] == nil or ord < oldest[e] then oldest[e] = ord end
            block[e] = block[e] + (depcounts[pid] or 0)
            cnt[e] = cnt[e] + 1
        end
    end
    local out = {}
    for _, e in ipairs(list) do
        local urgency = best[e] and (U[best[e]] or 0) or 0
        local blocking = block[e] > 10 and 10 or block[e]
        local neglect = maxorder > 0 and (10.0 * (maxorder - oldest[e]) / maxorder) or 0
        local score = 2.0 * urgency + 1.5 * blocking + neglect
        local line = string.format("%.3f\t%s\t%d\t%d\t%.1f", score, e, cnt[e], blocking, neglect)
        out[#out + 1] = { s = tonumber(string.format("%.3f", score)), e = e, line = line }
    end
    table.sort(out, function(a, b)
        if a.s ~= b.s then return a.s > b.s end
        if a.e ~= b.e then return a.e < b.e end
        return a.line < b.line
    end)
    local lines = {}
    for _, x in ipairs(out) do lines[#lines + 1] = x.line end
    -- an UNGROUPED bucket only when it is the whole frontier
    local named = {}
    for _, l in ipairs(lines) do if fields(l)[2] ~= "UNGROUPED" then named[#named + 1] = l end end
    if #named > 0 then lines = named end
    return lines
end
local scored = score_epics(rows)
if #scored == 0 then
    refuse("refused:no-eligible-work:could not score any epic",
        "rows were selected but none could be scored into an epic, so no cohesive batch exists",
        "run the select-rows query by hand and check each row carries rank, epic, order and packet id (the four columns _score_epics reads)")
end
local epic_count = #scored
local k = TOPK
if k > epic_count then k = epic_count end
if k < 1 then k = 1 end
local seed_num = cksum(SEED)

-- ── host routing ──────────────────────────────────────────────────────────────
local ROUTE, routed_pick = "seed", nil
if MY_CAP_LINE ~= "" and HOST_TIER ~= "low-end" then
    local roster = nonempty_lines(CAP_HOSTS)
    local my_rank
    for i, l in ipairs(text.lines(CAP_HOSTS)) do if fields(l)[1] == HOST_NAME then my_rank = i; break end end
    if my_rank and #roster >= 1 then
        local routing = score_epics(ROUTING_ROWS)
        local width = TOPK
        if #roster > width then width = #roster end
        if width > #routing then width = #routing end
        if width < 1 then width = 1 end
        local rot = tonumber(env.get("TILLANDSIAS_ROUTE_ROT") or "") or cksum(TODAY .. "\n")
        local slot = ((my_rank - 1 + rot) % width) + 1
        local in_scored = {}
        for i, l in ipairs(scored) do local e = fields(l)[2]; if not in_scored[e] then in_scored[e] = i end end
        for probe = 0, width - 1 do
            local s = ((slot - 1 + probe) % width) + 1
            local cand = routing[s] and fields(routing[s])[2] or ""
            if cand ~= "" and in_scored[cand] then
                routed_pick = in_scored[cand]
                k = width
                ROUTE = "rank:" .. my_rank .. "/" .. #roster .. ":width=" .. width
                break
            end
        end
    end
end
if SEED_EXPLICIT and ROUTE ~= "seed" then
    k = TOPK
    if k > epic_count then k = epic_count end
    if k < 1 then k = 1 end
    ROUTE = "seed"
end

-- ── the weighted pick ─────────────────────────────────────────────────────────
local EPS = 0.15
local probs = {}
do
    local s, total, n = {}, 0, math.min(k, #scored)
    for i = 1, n do
        local v = tonumber(fields(scored[i])[1]) or 0
        s[i] = v * v; total = total + s[i]
    end
    for i = 1, n do
        local w = total > 0 and s[i] / total or 1.0 / n
        local p = (1.0 - EPS) * w + EPS / k
        probs[i] = { p = tonumber(string.format("%.6f", p)), e = fields(scored[i])[2] }
    end
end
local pick
if ROUTE ~= "seed" then pick = routed_pick
else
    local total = 0
    for _, x in ipairs(probs) do total = total + x.p end
    if total <= 0 then pick = 1
    else
        local r = (seed_num % 1000000) / 1000000.0 * total
        local acc = 0
        for i, x in ipairs(probs) do
            acc = acc + x.p
            if r < acc then pick = i; break end
        end
        pick = pick or #probs
    end
end
local chosen = scored[pick] and fields(scored[pick])[2] or ""
local chosen_score = scored[pick] and fields(scored[pick])[1] or ""
if chosen == "" then
    refuse("refused:no-eligible-work:could not choose an epic", "the scored epics yielded no choice for this seed",
        "re-run without --seed or with another one, and widen --topk if few epics scored")
end

-- ── the batch ─────────────────────────────────────────────────────────────────
local function by_rank_order_pid(a, b)
    local fa, fb = fields(a), fields(b)
    local ra, rb = tonumber(fa[1]) or 0, tonumber(fb[1]) or 0
    if ra ~= rb then return ra < rb end
    if (fa[3] or "") ~= (fb[3] or "") then return (fa[3] or "") < (fb[3] or "") end
    if (fa[4] or "") ~= (fb[4] or "") then return (fa[4] or "") < (fb[4] or "") end
    return a < b
end
local batch = {}
do
    local sc = {}
    for _, l in ipairs(rows) do
        local f = fields(l)
        if f[2] == chosen then
            local urgency = 3 - (tonumber(f[1]) or 0)
            local onum = order_num(f[3])
            local neglect = maxorder > 0 and (10.0 * (maxorder - onum) / maxorder) or 0
            local str = string.format("%.3f", 2.0 * urgency + neglect)
            sc[#sc + 1] = { s = tonumber(str), o = f[3] or "", line = str .. "\t" .. l, row = l }
        end
    end
    table.sort(sc, function(a, b)
        if a.s ~= b.s then return a.s > b.s end
        if a.o ~= b.o then return a.o < b.o end
        return a.line < b.line
    end)
    for i = 1, math.min(BUDGET, #sc) do batch[i] = sc[i].row end
end
local function head(t, n)
    local out = {}
    for i = 1, math.min(n, #t) do out[i] = t[i] end
    return out
end
local function pids(t)
    local s = {}
    for _, l in ipairs(t) do s[fields(l)[4] or ""] = true end
    return s
end
local function min_rank(t)
    local m
    for _, l in ipairs(t) do local r = tonumber(fields(l)[1]); if r and (m == nil or r < m) then m = r end end
    return m
end

-- the most urgent claimable packet always rides along (.sh: top_urgent)
local URGENT_NOTE = ""
do
    local sorted = {}
    for i, l in ipairs(rows) do sorted[i] = l end
    table.sort(sorted, by_rank_order_pid)
    local top = sorted[1]
    if top and #batch > 0 then
        local f = fields(top)
        local ur, br = tonumber(f[1]) or 9, min_rank(batch) or 9
        if ur < br and not pids(batch)[f[4]] then
            local nb = { top }
            for _, l in ipairs(head(batch, BUDGET - 1)) do nb[#nb + 1] = l end
            batch = nb
            URGENT_NOTE = f[4]
        end
    end
end

-- a forge agent's own harness-validation row (.sh: HARNESS_NOTE)
local HARNESS_NOTE = ""
local AGENT = env.get("TILLANDSIAS_AGENT") or ""
if env.get("TILLANDSIAS_HOST_KIND") == "forge" and AGENT ~= "" and #batch > 0 and AGENT:match("^[a-z0-9-]+$") then
    local hr = select_rows({ "--tag", "harness-validation", "--tag", AGENT, "--limit", "5" })
    local cand = {}
    if hr.ok then for _, l in ipairs(text.lines(hr.stdout or "")) do if #fields(l) >= 4 then cand[#cand + 1] = l end end end
    table.sort(cand, by_rank_order_pid)
    local h = cand[1]
    if h then
        local hp = fields(h)[4]
        local nb = { h }
        if pids(batch)[hp] then
            for _, l in ipairs(batch) do if fields(l)[4] ~= hp then nb[#nb + 1] = l end end
        else
            for _, l in ipairs(head(batch, BUDGET - 1)) do nb[#nb + 1] = l end
        end
        batch = nb
        HARNESS_NOTE = hp
    end
end

-- ── cross-branch claims (1034-whsp) ───────────────────────────────────────────
local XB = env.get("TILLANDSIAS_XBRANCH_CHECK") or (ROOT .. "/scripts/lua/check-claims-across-branches.lua")
local function executable(p) return run({ "test", "-x", p }).ok == true end
local held, held_list = {}, {}
if #batch > 0 then
    local ids = {}
    for _, l in ipairs(batch) do local f = fields(l); if #f >= 3 and f[3] ~= "" then ids[#ids + 1] = f[3] end end
    local xb_rc, xb_out = 0, ""
    if #ids > 0 and XB:sub(-4) == ".lua" and run({ "test", "-f", XB }).ok then
        local runner = resolve_plan(false)
        if runner then
            local argv = { runner, "script", "run", XB, "--", "--batch" }
            for _, x in ipairs(ids) do argv[#argv + 1] = x end
            local r = run(argv, { cwd = ROOT })
            xb_out, xb_rc = r.stdout or "", r.code or 2
        else
            xb_out, xb_rc = "blocked:no-plan-binary", 2
        end
    elseif #ids > 0 and executable(XB) then
        local argv = { "bash", XB, "--batch" } -- native-argv: a test seam names a bash checker; Linux and macOS only
        for _, x in ipairs(ids) do argv[#argv + 1] = x end
        local r = run(argv)
        xb_out, xb_rc = r.stdout or "", r.code or 2
    end
    if #ids > 0 then
        if xb_rc == 1 then
            local set = {}
            for _, l in ipairs(text.lines(xb_out)) do
                local h = l:match("^claimed%-elsewhere:([^:]*):")
                if h and not set[h] then set[h] = true; held_list[#held_list + 1] = h end
            end
            table.sort(held_list)
            for _, h in ipairs(held_list) do
                held[h] = true
                log.raw("cross-branch: " .. h .. " is claimed on a sibling branch — dropped from this batch (1034-whsp)")
            end
            local nb = {}
            for _, l in ipairs(batch) do local f = fields(l); if #f < 3 or not held[f[3]] then nb[#nb + 1] = l end end
            batch = nb
        elseif xb_rc == 2 then
            log.raw("cross-branch: could not fold sibling branches — this says NOTHING about who holds these packets (1034-whsp)")
        end
    end
end
if #held_list > 0 then
    if URGENT_NOTE ~= "" and not pids(batch)[URGENT_NOTE] then URGENT_NOTE = "" end
    local cands = {}
    for _, l in ipairs(rows) do local f = fields(l); if #f >= 4 and not held[f[3]] then cands[#cands + 1] = l end end
    table.sort(cands, by_rank_order_pid)
    for _, c in ipairs(head(cands, 3)) do
        local f = fields(c)
        local cr, br = tonumber(f[1]) or 9, min_rank(batch) or 9
        if not (cr < br) then break end
        if pids(batch)[f[4]] then break end
        local skip = false
        if executable(XB) then
            -- native-argv: a test seam names a bash checker; Linux and macOS only
            if run({ "bash", XB, "--batch", f[3] }, { stdin = "" }).code == 1 then
                log.raw("cross-branch: " .. f[3] .. " is claimed on a sibling branch — dropped from this batch (1034-whsp)")
                skip = true
            end
        end
        if not skip then
            local nb = { c }
            for _, l in ipairs(head(batch, BUDGET - 1)) do nb[#nb + 1] = l end
            batch = nb
            URGENT_NOTE = f[4]
            break
        end
    end
end

-- ── output ────────────────────────────────────────────────────────────────────
local route_note = ""
if HOST_TIER == "low-end" then route_note = " route=tier:low-end"
elseif ROUTE ~= "seed" then route_note = " route=" .. ROUTE end
out.line(string.format("batch: epic=%s role=%s release=%s size=%d budget=%d score=%s seed=%s pick=%d/%d%s%s%s%s",
    chosen, ROLE, release, #batch, BUDGET, chosen_score, SEED, pick, k, route_note,
    URGENT_NOTE ~= "" and (" urgent=" .. URGENT_NOTE) or "",
    HARNESS_NOTE ~= "" and (" harness=" .. HARNESS_NOTE) or "", TIER_NOTE))
for _, l in ipairs(batch) do
    local f = fields(l)
    if (f[4] or "") ~= "" then
        out.line("packet\t" .. (f[3] or "") .. "\t" .. f[4] .. "\t" .. (f[5] or ""))
    end
end

-- host-scoped rows (1199-aw6m)
if HOST_NAME ~= "" and CAP_HOSTS ~= "" then
    local roster, rs = {}, {}
    for _, l in ipairs(text.lines(CAP_HOSTS)) do
        local h = (fields(l)[1] or ""):lower()
        if h ~= "" and not rs[h] then rs[h] = true; roster[#roster + 1] = h end
    end
    table.sort(roster)
    local function words(s) return " " .. s:gsub("[^a-z0-9]", " ") .. " " end
    local me = HOST_NAME:gsub("[^a-z0-9]", " ")
    local fragment_text -- lazily read, only when status --field is not available
    local function criteria_from_files(pid)
        if not fragment_text then
            local parts = { fs.read("plan/index.yaml") or "" }
            local names = fs.list("plan/index.d") or {}
            table.sort(names)
            for _, n in ipairs(names) do
                if n:find("%.yaml$") then parts[#parts + 1] = fs.read("plan/index.d/" .. n) or "" end
            end
            fragment_text = parts
        end
        local acc = {}
        for _, body in ipairs(fragment_text) do
            local inpkt, incrit = false, false
            for _, l in ipairs(text.lines(body)) do
                if l:sub(-#("packet_id: " .. pid)) == "packet_id: " .. pid and l:find("packet_id: " .. pid, 1, true) then
                    inpkt, incrit = true, false
                elseif inpkt and l:match("^%s*%-%s*packet_id:") then inpkt, incrit = false, false
                elseif inpkt and l:match("^%s*exit_criteria:") then incrit = true
                elseif inpkt and incrit and l:match("^%s*[a-z_]+:") and not l:match("^%s*%-") then incrit = false
                elseif inpkt and incrit then acc[#acc + 1] = l end
            end
        end
        return table.concat(acc, "\n"):lower()
    end
    for _, l in ipairs(batch) do
        local f = fields(l)
        local pid = f[4] or ""
        if #f >= 4 and pid ~= "" then
            local t = text.trim(plan("status", pid, "--field", "exit_criteria").stdout or "")
            if t:sub(1, 1) == "[" then t = t:lower() else t = "" end
            if t == "" then t = criteria_from_files(pid) end
            if t ~= "" and not words(t):find(" " .. me .. " ", 1, true) then
                local named = {}
                for _, h in ipairs(roster) do
                    if h ~= HOST_NAME and t:find(h, 1, true) then named[#named + 1] = h end
                end
                if #named > 0 then
                    out.line("host-scoped\t" .. ((f[3] or "") ~= "" and f[3] or pid) .. "\tits exit criteria name "
                        .. table.concat(named, ",") .. " and not " .. HOST_NAME
                        .. " — claimable and worth advancing, but the EVIDENCE must come from there (1199-aw6m)")
                end
            end
        end
    end
end

local unscored = 0
for _, l in ipairs(rows) do if fields(l)[1] == "99" then unscored = unscored + 1 end end
out.line(string.format("triage: eligible=%d grouped=%d ungrouped=%d epics=%d urgency_unscored=%d%s%s%s%s",
    eligible, grouped, ungrouped, epics, unscored,
    CAPS_FILTERED > 0 and (" caps_filtered=" .. CAPS_FILTERED) or "",
    TIER_FILTERED > 0 and (" tier_filtered=" .. TIER_FILTERED) or "",
    ACCEL_FILTERED > 0 and (" accel_filtered=" .. ACCEL_FILTERED .. "(" .. ACCEL_FILTERED_TAGS .. ")") or "",
    ACCEL_BRINGUP_TAGS ~= "" and (" accel_bringup=" .. ACCEL_BRINGUP_TAGS) or ""))
for i = 1, math.min(k, #scored) do
    local f = fields(scored[i])
    local p = "?"
    for _, x in ipairs(probs) do if x.e == f[2] then p = string.format("%.3f", x.p); break end end
    out.line(string.format("frontier\t%s\t%s\tpackets=%s\tblocking=%s\tneglect=%s\tp=%s", f[1], f[2], f[3], f[4], f[5], p))
end

verdict.emit("ok:select-work-batch:size=" .. #batch, 0)
