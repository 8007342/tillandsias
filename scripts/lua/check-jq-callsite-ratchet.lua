#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1375-tsfu, order:1247-jq4e, order:1443-xkwb, order:2701-gr4c
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_BOOTSTRAP_ALLOWLIST GIT_CEILING_DIRECTORIES TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- check-jq-callsite-ratchet.lua — ported from scripts/check-jq-callsite-ratchet.sh
-- (order 1375-tsfu).
--
-- WHY: an equivalent that is merely AVAILABLE does not become ADOPTION
-- (`rust_queries:` had one adopter in 454 litmus files, 902-5bf9). This guard
-- is the forcing function for `tillandsias-plan json get` (1375-rn9b): it
-- counts bare jq call sites, never reds the standing debt, refuses a NEW site
-- whose filter the binary already answers, warns on a new site outside that
-- subset, and moves the recorded floor one way only.
--
-- THE PATTERN. A jq call site is `jq` (or `$JQ`, `${JQ}`, `"$JQ"`) in COMMAND
-- POSITION followed by a flag, a quote, a dot or a `$`:
--   P1  ^[[:space:]]*(jq|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)
--   P2  ^[^#]*([|;&({`!:]|[[:space:]](if|then|do|else|elif|while|until))[[:space:]]*(jq|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)
--   P3  ^[[:space:]]*(if|then|do|else|elif|while|until|!)[[:space:]]+(jq|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)
-- A line counts once if it matches any. The patterns are POSIX EREs and are
-- run by `grep -E` itself (argv, no shell), so the port counts exactly what
-- the .sh counted. KNOWN NON-MATCHES: `resolve_tool jq`, `command -v jq`, a jq
-- after `#`. KNOWN LIMITS: a `#` inside a string before the jq hides the site.
--
-- POPULATION: tracked *.sh under scripts/, build.sh, launch.sh and
-- openspec/litmus-tests/*.yaml (`git ls-files`; a non-repository tree is
-- walked with find). The population against the bootstrap-shell allowlist is
-- printed on STDERR as `population=N bootstrap=N`, which
-- scripts/lua/check-decider-retirement.lua reads.
--
-- FLOOR: scripts/portability/jq-callsite-floor.txt, `<count> <path>` lines. A
-- NEW site is a file over its floor line, or with none; for a file over its
-- floor the LAST (count - floor) sites are the new ones.
--
--   ok:jq-callsites:<n>:floor:<f>                       0
--   blocked:jq-callsite-added:<file>:<filter>           (a line; then violation)
--   warn:jq-callsite-added-unsupported:<file>:<filter>  (a line)
--   violation:jq-callsites:<n>:floor:<f>                1  (was FAIL: in the .sh)
--   blocked:jq-ratchet-empty-population                 1
--   ok:jq-callsite-floor-rewritten:<lines>              0  (--ratchet)
--   could-not-run:jq-ratchet:<why>                      3
--
--   --ratchet   rewrite the floor down to today's counts (never up)
--   --root DIR  scan DIR instead of the repository (fixtures)

-- 2815-heta: the shared resolver, guarded. A fixture may run this decider
-- against a scratch root with no lib/lua, where require cannot load it.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end
local function afford(why, remedy)
    io.stderr:write("  why: " .. why .. "\n  remedy: " .. remedy .. "\n")
end

local ROOT, RATCHET = ".", false
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--ratchet" then RATCHET = true; i = i + 1
    elseif a == "--root" and arg[i + 1] then ROOT = arg[i + 1]; i = i + 2
    else
        afford("the guard takes only --ratchet and --root DIR, so '" .. a .. "' was not understood and nothing was counted",
            "tillandsias-plan script run scripts/lua/check-jq-callsite-ratchet.lua -- [--ratchet] [--root DIR]")
        verdict.emit("could-not-run:jq-ratchet:unknown-argument:" .. a, 3)
    end
end
if not (ROOT:sub(1, 1) == "/" or ROOT:find("^%a:[/\\]")) then
    local here = text.trim(proc.run{ argv = { "pwd" }, timeout_ms = 5000 }.stdout or "")
    ROOT = (ROOT == ".") and here or (here .. "/" .. ROOT)
end
local FLOOR = ROOT .. "/scripts/portability/jq-callsite-floor.txt"

local Q = "j" .. "q" -- composed, so this file is never a site of its own
local P1 = [=[^[[:space:]]*(]=] .. Q .. [=[|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)]=]
local P2 = [=[^[^#]*([|;&({`!:]|[[:space:]](if|then|do|else|elif|while|until))[[:space:]]*(]=] .. Q
    .. [=[|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)]=]
local P3 = [=[^[[:space:]]*(if|then|do|else|elif|while|until|!)[[:space:]]+(]=] .. Q .. [=[|"?\$\{?JQ\}?"?)[[:space:]]+(-|'|"|\.|\$)]=]

local function run(argv, opts)
    opts = opts or {}
    local r = proc.run{ argv = argv, cwd = opts.cwd, stdin = opts.stdin, timeout_ms = opts.timeout_ms or 120000 }
    return r.stdout or "", r.status == "exited" and r.code or -1
end
local function lines(s)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then out[#out + 1] = l end end
    return out
end
local function read(p)
    local o, c = run({ "cat", p })
    if c ~= 0 then return nil end
    return o
end

-- ── population ───────────────────────────────────────────────────────────────
local files = {}
-- GIT_CEILING_DIRECTORIES is handed to git explicitly: a fixture's scratch
-- tree sits inside a checkout, and without the ceiling git would answer for
-- the outer repository and list none of the tree's files.
local CEIL = env.get("GIT_CEILING_DIRECTORIES") or ""
local function git(args)
    local argv = { "git", "-C", ROOT }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, env = CEIL ~= "" and { GIT_CEILING_DIRECTORIES = CEIL } or nil, timeout_ms = 120000 }
    return r.stdout or "", r.status == "exited" and r.code or -1
end
local _, inside = git({ "rev-parse", "--is-inside-work-tree" })
local listing
if inside == 0 then
    listing = git({ "ls-files", "--", "scripts/*.sh", "build.sh", "launch.sh", "openspec/litmus-tests/*.yaml" })
else
    local a = run({ "find", "scripts", "-type", "f", "-name", "*.sh" }, { cwd = ROOT })
    local b = run({ "find", "openspec/litmus-tests", "-maxdepth", "1", "-type", "f", "-name", "*.yaml" }, { cwd = ROOT })
    listing = a .. "\n" .. b
    for _, f in ipairs({ "build.sh", "launch.sh" }) do
        if select(2, run({ "test", "-f", ROOT .. "/" .. f })) == 0 then
            listing = listing .. "\n" .. f
        end
    end
end
for _, f in ipairs(lines(listing)) do
    if f ~= "scripts/check-jq-callsite-ratchet.sh" then files[#files + 1] = f end
end
table.sort(files)

local allowlist = env.get("TILLANDSIAS_BOOTSTRAP_ALLOWLIST") or ""
if allowlist == "" then allowlist = "scripts/portability/bootstrap-shell-allowlist.txt" end
local allow = {}
for _, l in ipairs(lines(read(allowlist) or "")) do
    local p = l:match("^(%S+)")
    if p and p:sub(1, 1) ~= "#" then allow[p] = true end
end
local nb = 0
for _, f in ipairs(files) do if allow[f] then nb = nb + 1 end end
io.stderr:write(string.format("population=%d bootstrap=%d\n", #files, nb))

if #files == 0 then
    afford(ROOT .. " holds none of scripts/*.sh, build.sh, launch.sh or openspec/litmus-tests/*.yaml, so there is nothing to count; a count of 0 here would read as a tree with no jq, which it is not",
        "run it from a checkout, or point --root at one: tillandsias-plan script run scripts/lua/check-jq-callsite-ratchet.lua -- --root <checkout>")
    verdict.emit("blocked:jq-ratchet-empty-population", 1)
end

-- ── count: one grep over the population ─────────────────────────────────────
local argv = { "grep", "-cE", "-e", P1, "-e", P2, "-e", P3, "/dev/null" }
for _, f in ipairs(files) do argv[#argv + 1] = f end
local counted = run(argv, { cwd = ROOT, timeout_ms = 300000 })
local counts, order = {}, {}
for _, l in ipairs(lines(counted)) do
    local p, n = l:match("^(.*):(%d+)$")
    if p and p ~= "/dev/null" and n ~= "0" then counts[p] = tonumber(n); order[#order + 1] = p end
end
table.sort(order)

-- ── join with the floor ─────────────────────────────────────────────────────
local F = {}
for _, l in ipairs(lines(read(FLOOR) or "")) do
    if not l:match("^%s*#") and not l:match("^%s*$") then
        local c, p = l:match("^(%S+)%s+(%S+)")
        if p then F[p] = tonumber(c) end
    end
end
local joined = {}
for _, p in ipairs(order) do joined[#joined + 1] = { p, counts[p], F[p] or -1 } end
for p, f in pairs(F) do if not counts[p] then joined[#joined + 1] = { p, 0, f } end end
table.sort(joined, function(a, b) return a[1] < b[1] end)

local total, floor_sum = 0, 0
for _, j in ipairs(joined) do
    total = total + j[2]
    if j[3] >= 0 then floor_sum = floor_sum + j[3] end
end

if RATCHET then
    local out = { '# jq call-site floor (1375-tsfu): "<count> <path>", sorted by path.',
        "# Rewritten DOWN ONLY by scripts/lua/check-jq-callsite-ratchet.lua --ratchet." }
    local kept = 0
    for _, j in ipairs(joined) do
        local n, f = j[2], j[3]
        local keep = (f < 0 or n < f) and n or f
        if keep > 0 then out[#out + 1] = keep .. " " .. j[1]; kept = kept + 1 end
    end
    run({ "mkdir", "-p", ROOT .. "/scripts/portability" })
    local _, c = run({ "tee", FLOOR }, { stdin = table.concat(out, "\n") .. "\n" })
    if c ~= 0 then verdict.emit("could-not-run:jq-ratchet:floor-unwritable", 3) end
    verdict.emit("ok:jq-callsite-floor-rewritten:" .. kept, 0)
end

-- The filter of a matching line: the first single-quoted string after the jq
-- token, else a bare dot-path argument. sed -E, as the .sh ran it.
local function filter_of(line)
    -- native-argv: the .sh's exact sed -E extraction, kept so the classified filter is unchanged by the port
    local a = run({ "sed", "-nE", [=[s/.*(]=] .. Q .. [=[|JQ\}?"?)[[:space:]][^']*'([^']*)'.*/\2/p]=] }, { stdin = line .. "\n" })
    a = lines(a)[1]
    if a and a ~= "" then return a end
    -- native-argv: the .sh's exact sed -E extraction, kept so the classified filter is unchanged by the port
    local b = run({ "sed", "-nE", [=[s/.*(]=] .. Q .. [=[|JQ\}?"?)[[:space:]]+(-[A-Za-z]+[[:space:]]+)*(\.[^[:space:]|;)]*).*/\3/p]=] },
        { stdin = line .. "\n" })
    return lines(b)[1] or ""
end

local PLAN
local function resolve_plan()
    if PLAN then return true end
    local p = named_plan_bin() or ""
    if p == "" then p = "target/release/tillandsias-plan" end
    local _, c = run({ p, "capabilities" })
    if c ~= 0 then return false end
    PLAN = p
    return true
end

local blocked = false
for _, j in ipairs(joined) do
    local path, n, f = j[1], j[2], j[3]
    local new = (f < 0) and n or (n - f)
    if new > 0 then
        if not resolve_plan() then
            afford(path .. " has more jq sites than its floor, and only tillandsias-plan json get --parse-only can say whether the new filter is one it already answers",
                "cargo build --release -p tillandsias-plan, or set TILLANDSIAS_PLAN_BIN to a built tillandsias-plan")
            verdict.emit("could-not-run:jq-ratchet:no-plan-binary (new site in " .. path .. " cannot be classified)", 3)
        end
        local hits = lines(run({ "grep", "-E", "-e", P1, "-e", P2, "-e", P3, ROOT .. "/" .. path }))
        for k = math.max(1, #hits - new + 1), #hits do
            local flt = filter_of(hits[k])
            local _, pc = run({ PLAN, "json", "get", "--parse-only", flt })
            if flt ~= "" and pc == 0 then
                print("blocked:jq-callsite-added:" .. path .. ":" .. flt)
                print("  why: tillandsias-plan json get already answers '" .. flt .. "', so a new jq call adds a dependency the repo is retiring (1375-rn9b)")
                print("  remedy: tillandsias-plan json get '" .. flt .. "' (same flags, same argument order as jq)")
                blocked = true
            else
                print("warn:jq-callsite-added-unsupported:" .. path .. ":" .. (flt ~= "" and flt or "<no literal filter>"))
            end
        end
    end
end

if blocked then verdict.emit(string.format("violation:jq-callsites:%d:floor:%d", total, floor_sum), 1) end
verdict.emit(string.format("ok:jq-callsites:%d:floor:%d", total, floor_sum), 0)
