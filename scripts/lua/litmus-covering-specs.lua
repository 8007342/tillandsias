#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:748-tkjx, order:885-92iu, order:921-vtf4, order:923-mp4w, order:1437-yfuh, order:2326-b52d, order:2908-tjnj
-- @env TILLANDSIAS_LITMUS_TESTS_DIR TILLANDSIAS_LITMUS_BINDINGS TILLANDSIAS_GATE_DIFF_BASE
-- @read-env TILLANDSIAS_LITMUS_TESTS_DIR TILLANDSIAS_LITMUS_BINDINGS
--
-- litmus-covering-specs.lua — "which litmus specs cover the file I just edited?"
-- (Port of the .sh of the same name.)
--
-- A QUERY, not a gate and not a second list: the map from a file to its specs is derived
-- at call time from the litmus corpus and the bindings registry. ./build.sh --check runs no
-- litmus on purpose, so an editor of a shared file needs a way to ask what to re-run; on
-- 2026-08-15 one could not, and a red pin rode a green gate.
--
--   script run scripts/lua/litmus-covering-specs.lua -- <path>...
--   ... -- --changed [<ref>]     the working tree's and this branch's files, or those since <ref>
--   ... -- --run <path>... | --run --changed [<ref>]    the run-litmus-test.sh lines instead
--   ... -- --relay-scope [--all-covering] <base> | --paths <path>...
--
-- ROWS, then one verdict line:
--   <path>\tspec:<id>\ttest:<name>\tmatch:declared|command\tbinding:bound|unbound
--   ok:litmus-coverage:<n>-spec(s)     0 is a real answer: nothing covers it, and no warning
-- declared: the test's preconditions say `workspace contains <path>`, an authored claim.
-- command:  the path appears elsewhere in the test. Real coverage, weaker evidence.
-- unbound:  no spec binds the test, so it runs in no suite (885-92iu). Printed, never counted.
--
-- --relay-scope (1437-yfuh) splits the covering specs into what a relay runs now and what
-- the daily cut runs later, one line per SPEC:
--   run:<declared|command>:<spec>\t<path>\t<size>
--   deferred:<size|phase|cap>:<spec>\t<path>\t<size>
--   ok:litmus-relay-scope:run=<n> deferred=<m>
--     a phase other than pre-build defers; a declared match runs at any size; a command match
--     runs when instant or quick. <size> is the largest among the spec's running tests. Past 15
--     running specs (declared first, then by name) the rest defer, unless --all-covering.
--     An edited litmus file covers itself: no test names its own path (the f18dc0d74 miss).
-- A test with no phase line is `runtime` and with no size line `instant`, as the runner reads them.
--
-- NO ANSWER IS NOT AN EMPTY ANSWER: could-not-run:litmus-coverage:<why>, exit 3.

local fixture = require "common.fixture"
local ROOT = fixture.repo_root()
local DEFAULT_PHASE, DEFAULT_SIZE, CAP = "runtime", "instant", 15
local function set(name, default) local v = env.get(name); if v and v ~= "" then return v end return default end
local TESTS = set("TILLANDSIAS_LITMUS_TESTS_DIR", ROOT .. "/openspec/litmus-tests")
local BINDINGS = set("TILLANDSIAS_LITMUS_BINDINGS", ROOT .. "/openspec/litmus-bindings.yaml")
local function no_answer(why, detail)
    log.raw("litmus-covering-specs: " .. detail)
    verdict.emit("could-not-run:litmus-coverage:" .. why, 3)
end
local function usage()
    log.raw("usage: litmus-covering-specs.lua -- [--run] <path>... | [--run] --changed [<ref>] | --relay-scope [--all-covering] <base> | --relay-scope [--all-covering] --paths <path>...")
    verdict.emit("refused:litmus-coverage:usage", 2)
end

-- ── the corpus ──────────────────────────────────────────────────────────────
-- The document's own fields: column zero, first occurrence. Steps nest a `size:` and a
-- `phase:` of their own. CLAIMS is the set of paths the preconditions declare.
local function parse(body)
    local t, inpre = { claims = {} }, false
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        local key, rest = line:match("^([a-z_]+):(.*)$")
        if key then inpre = key == "preconditions" end
        if key and t[key] == nil and rest:find("^[ \t]") and (key == "name" or key == "spec" or key == "phase" or key == "size") then
            local v = text.trim(rest)
            if v ~= "" then t[key] = v end
        end
        if inpre then
            local p = line:match("workspace contains (.*)$")
            if p then t.claims[text.trim(p)] = true end
        end
    end
    return t
end

local function listing()
    local r = proc.run{ argv = { "find", TESTS, "-maxdepth", "1", "-name", "*.yaml" }, timeout_ms = 60000 }
    if r.status ~= "exited" or r.code ~= 0 then no_answer("corpus-unreadable", "cannot list " .. TESTS .. ": " .. text.trim(r.stderr or tostring(r.status))) end
    return text.lines(text.trim(r.stdout or ""))
end
local function read(path, why)
    local ok, body = pcall(fs.read, path)
    if not ok or not body then no_answer(why, "cannot read " .. path) end
    return body
end

-- rows(targets, with_self): one row per (path, test), sorted; bound says whether it runs.
local function rows(targets, with_self)
    local want, out_rows, seen = {}, {}, {}
    for _, p in ipairs(targets) do if p ~= "" and not seen[p] then seen[p] = true; want[#want + 1] = p end end
    local files = listing()
    local bound = {}
    for line in (read(BINDINGS, "bindings-unreadable") .. "\n"):gmatch("([^\n]*)\n") do
        local name = line:match("^[ \t]+%- (litmus:.*)$")
        if name then bound[text.trim(name)] = true end
    end
    for _, f in ipairs(files) do
        local body = read(f, "corpus-unreadable")
        local own = with_self and seen["openspec/litmus-tests/" .. f:match("[^/]*$")] and "openspec/litmus-tests/" .. f:match("[^/]*$")
        local t
        for _, p in ipairs(want) do
            local named = body:find(p, 1, true) ~= nil
            if named or p == own then
                t = t or parse(body)
                if t.name then
                    out_rows[#out_rows + 1] = { path = p, spec = t.spec or "", test = t.name, bound = bound[t.name] or false,
                        match = (t.claims[p] or p == own) and "declared" or "command", phase = t.phase or DEFAULT_PHASE, size = t.size or DEFAULT_SIZE }
                end
            end
        end
    end
    local function key(r) return table.concat({ r.path, r.spec, r.test, r.match, r.phase, r.size }, "\t") end
    table.sort(out_rows, function(a, b) return key(a) < key(b) end)
    return out_rows
end

-- ── the two answers ─────────────────────────────────────────────────────────
local function query(targets, as_commands)
    local n, counted = 0, {}
    for _, r in ipairs(rows(targets, false)) do
        if not as_commands then
            out.line(r.path .. "\tspec:" .. r.spec .. "\ttest:" .. r.test .. "\tmatch:" .. r.match .. "\tbinding:" .. (r.bound and "bound" or "unbound"))
        end
        if r.bound and r.spec ~= "" and not counted[r.spec] then
            counted[r.spec] = true; n = n + 1
            if as_commands then out.line("scripts/run-litmus-test.sh " .. r.spec .. " --phase " .. r.phase .. " --size " .. r.size .. " --compact") end
        end
    end
    verdict.emit("ok:litmus-coverage:" .. n .. "-spec(s)", 0)
end

local RANK = { ["run:declared"] = 1, ["run:command"] = 2, ["deferred:size"] = 3, ["deferred:phase"] = 4 }
local SIZES = { instant = 1, quick = 2, long = 3, large = 4 }
local function larger(a, b) return (SIZES[a] or 5) > (SIZES[b] or 5) end
local function relay_scope(targets, all)
    local specs, order = {}, {}
    for _, r in ipairs(rows(targets, true)) do
        if r.bound and r.spec ~= "" then
            local class = r.phase ~= "pre-build" and "deferred:phase" or r.match == "declared" and "run:declared"
                or (r.size == "instant" or r.size == "quick") and "run:command" or "deferred:size"
            local s = specs[r.spec]
            if not s then s = { spec = r.spec, class = class, path = r.path }; specs[r.spec] = s; order[#order + 1] = s end
            -- The rows are sorted, so the first path of the best class is the smallest.
            if RANK[class] < RANK[s.class] then s.class, s.path = class, r.path end
            local kind = class:find("^run") and "run_size" or "any_size"
            if not s[kind] or larger(r.size, s[kind]) then s[kind] = r.size end
        end
    end
    table.sort(order, function(a, b)
        if RANK[a.class] ~= RANK[b.class] then return RANK[a.class] < RANK[b.class] end
        return a.spec < b.spec
    end)
    local run, later = 0, {}
    for _, s in ipairs(order) do
        local tail = ":" .. s.spec .. "\t" .. s.path .. "\t" .. (s.run_size or s.any_size)
        if s.class:find("^deferred") then later[#later + 1] = s.class .. tail
        elseif not all and run >= CAP then later[#later + 1] = "deferred:cap" .. tail
        else run = run + 1; out.line(s.class .. tail) end
    end
    for _, l in ipairs(later) do out.line(l) end
    verdict.emit("ok:litmus-relay-scope:run=" .. run .. " deferred=" .. #later, 0)
end

-- ── what changed ────────────────────────────────────────────────────────────
-- A diff git refuses is no answer: an empty list would say nothing covers the change.
local function diff(...)
    local argv = { "git", "diff", "--name-only", ... }
    local r = proc.run{ argv = argv, timeout_ms = 60000 }
    if r.status ~= "exited" or r.code ~= 0 then no_answer("diff-failed", table.concat(argv, " ") .. ": " .. text.trim(r.stderr or tostring(r.status))) end
    return text.lines(text.trim(r.stdout or ""))
end
local function changed(ref)
    if ref and ref ~= "" then return diff(ref) end
    -- "What am I about to push", not "what is dirty".
    local all = {}
    for _, part in ipairs({ diff(), diff("--cached"), diff(set("TILLANDSIAS_GATE_DIFF_BASE", "origin/linux-next") .. "...HEAD") }) do
        for _, p in ipairs(part) do all[#all + 1] = p end
    end
    return all
end

local args = {}
for _, a in ipairs(arg) do args[#args + 1] = a end
local function take(word) if args[1] == word then table.remove(args, 1); return true end return false end

if take("--relay-scope") then
    local all = take("--all-covering")
    if take("--paths") then relay_scope(args, all) end
    if not args[1] or args[1] == "" then usage() end
    relay_scope(diff(args[1] .. "...HEAD"), all)
end
local as_commands = take("--run")
if take("--changed") then query(changed(args[1]), as_commands) end
if not args[1] then usage() end
query(args, as_commands)
