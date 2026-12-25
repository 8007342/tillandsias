#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2524-mbnd, order:1577-g96z, order:1570-k5yt, order:1577-57u3, order:1589-hm2r, order:2470-jqnv, spec:ci-release
-- @env TILLANDSIAS_CARRIED_BASE TILLANDSIAS_CARRIED_HEAD TILLANDSIAS_CARRIED_REF TILLANDSIAS_CARRIED_NO_FETCH TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_CARRIED_GH PATH HOME GH_CONFIG_DIR XDG_CONFIG_HOME
--
-- check-carried-obligations.lua — what does THIS change owe each carried
-- obligation backlog? The rule is methodology/convergence.yaml
-- `carried_obligations` (1570-k5yt; spec ci-release req-id ec267f02): a change
-- that touches a backlog's AREA is DUE, and a due change carries ONE item (the
-- backlog's counter at HEAD is below its counter at BASE) or ONE waiver line
-- (`Carried-Waiver: <backlog> <reason>` as a commit trailer on the change).
-- Silence is the only thing refused, and only at landing; a work-ref push
-- warns. A change outside the area owes nothing and is never shown the
-- obligation. An agent learns what it owes from THIS output, never from prose.
--
-- One stdout line per backlog, then one verdict:
--   carried:<backlog>:not-due
--   carried:<backlog>:paid:<item>
--   carried:<backlog>:waived:<reason>
--   carried:<backlog>:due:<item> (<n> lines)        + candidates and the exact
--                                                     waiver line on stderr
--   carried:<backlog>:unsupported-counter           (a backlog this guard cannot count)
--   ok:carried-obligations:backlogs=<n> due=<n> silent=<n>          exit 0
--   violation:carried:<backlog>:silent                              exit 1  (--landing only,
--                                                                   stage gentle/enforced)
--   violation:carried:<backlog>:waiver-not-a-trailer                exit 1  (--landing; a
--                                                                   Carried-Waiver line git did not
--                                                                   parse: not in the last paragraph)
--   skip:carried-obligations:no-base:<ref>                          exit 0
-- The ok: line ends ` counter=<backlog>:<n>` for each backlog it can count.
-- --burndown prints one burndown:<backlog>:... line per backlog (the stall
-- trigger, from the land commits' Carried trailers) and
-- ok:carried-burndown:backlogs=<n> fired=<k>; see the --burndown block.
--
-- DUE is the change's own diff, `git diff --name-only BASE...HEAD` (BASE
-- defaults to origin/linux-next, as the -added deciders do), against the
-- backlog's `area` globs (`*` stays inside one path segment, `**` crosses).
-- A backlog that names a `module_table` is also MODULE-BOUND (2524-mbnd): it is
-- due only when a changed path in the area belongs to a module of that table,
-- as a listed script, its scripts/lua port, or the test of either, and only
-- that module's MODULE-BOUND scripts are offered. With none of them small
-- enough to carry, nothing is owed. EDITING a listed script owes that script's
-- own port or a waiver, outside the area and over the ceiling too, unless it is
-- KEEP-SHELL: the edit is the cheapest moment to port it. Porting a listed
-- script below scripts/ pays (paid:retired-listed:<path>).
-- PAID means the counter of EXISTING items fell — for shell-to-lua, the
-- population check-shell-ratchet.lua counts as `sh=` (top-level scripts/
-- check-/test-/verify-/guard- .sh outside bootstrap-shell-allowlist.txt), read
-- at the MERGE BASE and at HEAD with `git ls-tree` so both ends are measured
-- the same way and the base is the change's own, not a trunk that moved. Removing a floor line for a file already gone changes nothing here,
-- which is the point (convergence.yaml counter: slack is not debt).
-- WAIVED is a trailer read with `git log --format=%(trailers:key=Carried-
-- Waiver,valueonly) BASE..HEAD` (the Native-Lint precedent, 1235-rfub);
-- reasons are COUNTED, NOT JUDGED at the gentle stage.
--
-- THE SUGGESTION is the backlog's smallest existing items at or under
-- `item_ceiling_lines`, deciders before fixtures (fixtures stay shell longest:
-- native process conformance is open, 1543-ffhg/1544-cnae), up to five, and
-- the one offered is picked by the work ref's order modulo five so two
-- concurrent changes are not steered onto the same file.
--
-- WRAPPERS are sized as their exec'd callee, so a 4-line exec shim onto a
-- 450-line script is not offered as small (`wrapper-of:<callee>` on stderr).
--
-- TAKEN ITEMS are skipped: a .sh another open origin/work/* ref deletes is
-- never offered, and each skip prints `taken-by:work/<ref> <item>` on stderr
-- (two hosts ported the same offered item on 2026-10-10). Since 1589-hm2r the
-- work refs are FETCHED right before they are judged, and each taken-by and
-- offer line says which snapshot it judged (snapshot=<iso>, or
-- snapshot=stale:<age> when it could not fetch): the guard used to judge
-- whatever the last fetch left. The item a change PAYS is held to the same
-- test: one another open work ref already deletes is refused on every push as
-- refused:carried:paid-but-taken-by:work/<ref>:<item>, and a
-- `Carried-Waiver: <backlog> conflict:<item> (#<pr>)` trailer clears it.
--
-- WHAT IT CANNOT SEE: uncommitted work (it reads BASE...HEAD, the change as it
-- will be pushed); a port on a ref not yet pushed or fetched;
-- whether a waiver's reason is TRUE (gentle stage: counted, not judged). Only
-- the shell-to-lua counter is implemented; any other backlog prints
-- unsupported-counter rather than a guess.
--
-- Arguments: --landing  refuse a due, silent change (the land queue's mode).

-- 2815-heta: the shared resolver, guarded. A fixture may run this decider
-- against a scratch root with no lib/lua, where require cannot load it.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end
local BASE = env.get("TILLANDSIAS_CARRIED_BASE")
if not BASE or BASE == "" then BASE = env.get("TILLANDSIAS_GATE_DIFF_BASE") end
if not BASE or BASE == "" then BASE = "origin/linux-next" end
local HEAD = env.get("TILLANDSIAS_CARRIED_HEAD")
if not HEAD or HEAD == "" then HEAD = "HEAD" end
local LANDING = false
local BURNDOWN = false
for i = 1, #arg do
    if arg[i] == "--landing" then LANDING = true end
    if arg[i] == "--burndown" then BURNDOWN = true end
end

local function git(args)
    local argv = { "git" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run({ argv = argv, timeout_ms = 120000 })
    return (r.status == "exited" and r.code == 0), (r.stdout or "")
end
local function lines(s)
    local out = {}
    for _, l in ipairs(text.lines(s)) do if l ~= "" then out[#out + 1] = l end end
    return out
end

local base_ok = git({ "rev-parse", "--verify", "--quiet", BASE .. "^{commit}" })
if not base_ok then
    verdict.skip("carried-obligations", "no-base:" .. BASE)
end

local _, mb = git({ "merge-base", BASE, HEAD })
local MERGE_BASE = text.trim(mb)
if MERGE_BASE == "" then MERGE_BASE = BASE end

-- ── the rule, read from methodology ────────────────────────────────────────
local ok_m, mtext = pcall(fs.read, "methodology/convergence.yaml")
local ok_y, conv = false, nil
if ok_m then ok_y, conv = pcall(yaml.parse, mtext) end
local backlogs = (ok_y and type(conv) == "table" and type(conv.carried_obligations) == "table"
    and conv.carried_obligations.backlogs) or nil
if type(backlogs) ~= "table" or #backlogs == 0 then
    verdict.emit("blocked:carried-obligations:no-backlog-table", 2,
        "methodology/convergence.yaml carried_obligations.backlogs did not parse to a non-empty list; nothing can be judged")
end

-- ── the change ─────────────────────────────────────────────────────────────
local _, diff = git({ "diff", "--name-only", BASE .. "..." .. HEAD })
local changed = lines(diff)
local _, tr = git({ "log", "--format=%(trailers:key=Carried-Waiver,valueonly)", BASE .. ".." .. HEAD })
local waivers = {} -- backlog -> first reason
for _, l in ipairs(lines(tr)) do
    local b, reason = text.trim(l):match("^(%S+)%s+(.+)$")
    if b and not waivers[b] then waivers[b] = text.trim(reason) end
end
-- A `Carried-Waiver:` line git did NOT parse as a trailer: git reads trailers
-- ONLY from a message's LAST paragraph, so a waiver written above the
-- Co-Authored-By block is invisible to %(trailers) (measured on 1570-25iq,
-- 2026-10-10). Found in the raw messages, it is NAMED rather than ignored.
local _, raw = git({ "log", "--format=%B", BASE .. ".." .. HEAD })
local unparsed = {} -- backlog -> the raw line
for _, l in ipairs(lines(raw)) do
    local b = l:match("^Carried%-Waiver:%s*(%S+)")
    if b and not waivers[b] and not unparsed[b] then unparsed[b] = l end
end

local function glob_to_pattern(g)
    local p = g:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0")
    p = p:gsub("%*%*", "\1"):gsub("%*", "[^/]*"):gsub("\1", ".*")
    return "^" .. p .. "$"
end
local function in_area(area)
    for _, path in ipairs(changed) do
        for _, g in ipairs(area) do
            if path:match(glob_to_pattern(g)) then return path end
        end
    end
    return nil
end

-- ── the shell-to-lua counter, at a ref ─────────────────────────────────────
-- The POPULATION is data on the backlog (convergence.yaml `population` globs,
-- `population_excludes` allowlist), so the guard, the burndown and any reader
-- count one set (1577-57u3). Read at a REF with `git ls-tree -l`/`git show`,
-- so the merge base, the head and every burndown window end are measured the
-- same way. A backlog with no `population` keeps the four ratchet prefixes.
local DEFAULT_POPULATION = { "scripts/check-*.sh", "scripts/test-*.sh", "scripts/verify-*.sh", "scripts/guard-*.sh" }

-- A WRAPPER is at most WRAPPER_MAX_CODE code lines (not blank, not a comment)
-- whose exec names another population file. It is counted ONCE, with its
-- callee: porting the callee alone leaves the wrapper, which then counts in
-- the callee's place, so only porting (or retiring) both pays. A wrapper onto
-- a script OUTSIDE the population is that script's only representative and
-- stays counted (test-mo-full-attest.sh -> mo-full-attest.sh).
local WRAPPER_MAX_CODE, WRAPPER_MAX_BYTES = 10, 4096
local function exec_callee_of(content)
    local code, callee = 0, nil
    for _, l in ipairs(text.lines(content)) do
        if l:match("%S") and not l:match("^%s*#") then
            code = code + 1
            callee = callee or l:match("^%s*exec%s.-([%w%-_.]+%.sh)")
        end
    end
    if code <= WRAPPER_MAX_CODE and callee then return "scripts/" .. callee end
    return nil
end

local function shell_population(ref, b)
    local globs = (type(b) == "table" and type(b.population) == "table" and #b.population > 0) and b.population or DEFAULT_POPULATION
    local pats = {}
    for _, g in ipairs(globs) do pats[#pats + 1] = glob_to_pattern(g) end
    local excl = (type(b) == "table" and type(b.population_excludes) == "string") and b.population_excludes
        or "scripts/portability/bootstrap-shell-allowlist.txt"
    local _, allow = git({ "show", ref .. ":" .. excl })
    local boot = {}
    for _, l in ipairs(text.lines(allow)) do
        local f = l:match("^%s*(%S+)")
        if f and not f:find("^#") then boot[f] = true end
    end
    local _, tree = git({ "ls-tree", "-l", ref, "scripts/" })
    local set, sizes = {}, {}
    for _, row in ipairs(lines(tree)) do
        local size, f = row:match("^%S+%s+blob%s+%S+%s+(%d+)\t(.+)$")
        if f and f:match("^scripts/[^/]+$") and not boot[f] then
            for _, pat in ipairs(pats) do
                if f:match(pat) then set[f] = true; sizes[f] = tonumber(size); break end
            end
        end
    end
    local pop = {}
    for f in pairs(set) do
        local wrapped = false
        if sizes[f] and sizes[f] <= WRAPPER_MAX_BYTES then
            local _, c = git({ "show", ref .. ":" .. f })
            local callee = exec_callee_of(c)
            wrapped = callee ~= nil and callee ~= f and set[callee] == true
        end
        if not wrapped then pop[#pop + 1] = f end
    end
    table.sort(pop)
    return pop
end
-- ORDER 2219-crmv: a RETIRED uncounted script pays too. Deleting a top-level
-- scripts/*.sh outside the population (a wrapper or a tombstone) is exactly
-- the cleanup the backlog wants, yet it lowers no counter, so it used to need
-- an uncounted-item waiver. It pays when the change deletes more top-level
-- scripts/*.sh (bootstrap shell and the population excluded: the counter
-- above judges those) than it adds, so a rename, or a delete beside a new
-- script, never does. Returns the first such deletion.
local function retired_uncounted(base, head, b)
    local globs = (type(b) == "table" and type(b.population) == "table" and #b.population > 0) and b.population or DEFAULT_POPULATION
    local pats = {}
    for _, g in ipairs(globs) do pats[#pats + 1] = glob_to_pattern(g) end
    local function in_pop(f)
        for _, pat in ipairs(pats) do if f:match(pat) then return true end end
        return false
    end
    local excl = (type(b) == "table" and type(b.population_excludes) == "string") and b.population_excludes
        or "scripts/portability/bootstrap-shell-allowlist.txt"
    local function top_sh(ref)
        local _, allow = git({ "show", ref .. ":" .. excl })
        local boot = {}
        for _, l in ipairs(text.lines(allow)) do
            local f = l:match("^%s*(%S+)")
            if f and not f:find("^#") then boot[f] = true end
        end
        local _, tree = git({ "ls-tree", "--name-only", ref, "scripts/" })
        local set = {}
        for _, f in ipairs(lines(tree)) do
            if f:match("^scripts/[^/]+%.sh$") and not boot[f] and not in_pop(f) then set[f] = true end
        end
        return set
    end
    local at_base, at_head = top_sh(base), top_sh(head)
    local deleted, added = {}, 0
    for f in pairs(at_base) do if not at_head[f] then deleted[#deleted + 1] = f end end
    for f in pairs(at_head) do if not at_base[f] then added = added + 1 end end
    if #deleted <= added then return nil end
    table.sort(deleted)
    return deleted[1]
end

-- ── the forge-helper-shell counter, at a ref (order 2049-w2q6 / 2049-74tx) ──
-- openspec change forge-lua-helpers D4: the shell-outs in the forge image's
-- sourced helpers, images/default/lib-*.sh, are a carried-obligation backlog
-- judged here, not by a second gate step. An ITEM is one external command at
-- a command position on a code line (start of line, or after |, ;, &&, ||,
-- $( or a backtick), named `<file>:<cmd>:<k>` for its k-th occurrence in that
-- file. Porting a helper body to images/default/lua/ removes its sites, so the
-- count falls and the change is paid. The command list is the census's:
-- the text tools and the fetch/hash/clock tools the five helpers spend their
-- forks on. A builtin (echo, printf, read, test, [) is not a shell-out.
local HELPER_SHELL_CMDS = {
    "sed", "awk", "grep", "cut", "tr", "sort", "uniq", "head", "tail", "wc",
    "curl", "jq", "date", "sha256sum", "shasum", "cksum", "git", "python3", "node", "cat",
}
local HELPER_SHELL_SET = {}
for _, c in ipairs(HELPER_SHELL_CMDS) do HELPER_SHELL_SET[c] = true end
local HELPER_DEFAULT_POPULATION = { "images/default/lib-*.sh", "images/default/config-overlay/mcp/mcp-usage-log.sh" }

local RESERVED_BEFORE_COMMAND = {
    ["if"] = true, ["elif"] = true, ["while"] = true, ["until"] = true,
    ["then"] = true, ["do"] = true, ["else"] = true, ["time"] = true,
}

-- The external commands at command positions on one code line, in order.
local function helper_shell_outs(line)
    if line:match("^%s*#") then return {} end
    local found = {}
    -- Normalise every command separator to a newline, then read each segment's
    -- first word.
    local l = line:gsub("%$%(", "\n"):gsub("`", "\n"):gsub("&&", "\n"):gsub("||", "\n")
        :gsub("|", "\n"):gsub(";", "\n")
    for seg in (l .. "\n"):gmatch("([^\n]*)\n") do
        -- skip leading assignments, `command`, `exec`, `!`, `(`, `{`, and the
        -- reserved words a command can follow (2748-zf5g: `if ! grep` hid
        -- its grep, so a port moving a fork behind one booked a false drain)
        local rest = seg
        while true do
            local nxt = rest:match("^%s*[%(%{!]%s*(.*)$")
                or rest:match("^%s*[%a_][%w_]*=%S*%s+(.*)$")
                or rest:match("^%s*command%s+(.*)$")
                or rest:match("^%s*exec%s+(.*)$")
            if not nxt then
                local kw, after = rest:match("^%s*(%a+)%s+(.*)$")
                if kw and RESERVED_BEFORE_COMMAND[kw] then nxt = after end
            end
            if not nxt or nxt == rest then break end
            rest = nxt
        end
        local w = rest:match("^%s*([%w%._%-]+)")
        if w and HELPER_SHELL_SET[w] then found[#found + 1] = w end
    end
    return found
end

local function helper_shell_population(ref, b)
    local globs = (type(b) == "table" and type(b.population) == "table" and #b.population > 0) and b.population
        or HELPER_DEFAULT_POPULATION
    local pats = {}
    for _, g in ipairs(globs) do pats[#pats + 1] = glob_to_pattern(g) end
    local _, tree = git({ "ls-tree", "-r", "--name-only", ref, "images/default/" })
    local pop = {}
    for _, f in ipairs(lines(tree)) do
        local hit = false
        for _, pat in ipairs(pats) do if f:match(pat) then hit = true; break end end
        if hit then
            local _, c = git({ "show", ref .. ":" .. f })
            local seen = {}
            for _, l in ipairs(text.lines(c or "")) do
                for _, cmd in ipairs(helper_shell_outs(l)) do
                    seen[cmd] = (seen[cmd] or 0) + 1
                    pop[#pop + 1] = f .. ":" .. cmd .. ":" .. seen[cmd]
                end
            end
        end
    end
    table.sort(pop)
    return pop
end

local COUNTERS = { ["shell-to-lua"] = shell_population, ["forge-helper-shell"] = helper_shell_population }

-- ── --burndown: has the stall trigger fired? (1577-57u3) ──────────────────
-- Per backlog, the last `window_size` DUE integrations on BASE's first-parent
-- history, read from the `Carried:` trailers the land queue writes (1577-568c):
--   burndown:<b>:count=<n>:stage=<s>:window=<k>:paid=<p>:waived=<v>:silent=<q>:trigger=<fired|clear>
-- count is the counter at BASE. The trigger FIRES when the window is full
-- (k = window_size) and the counter at BASE is not below the counter at the
-- first parent of the window's oldest landing, at stage advisory or gentle
-- (triggers.advisory_to_gentle / gentle_to_enforced). A short window is clear:
-- landings before 1577-568c carry no trailer and are not counted, never
-- guessed. A fired trigger is not a failure (exit 0); the coordinator turns it
-- into one plain ask to the operator (governance).
if BURNDOWN then
    local W = tonumber(conv.carried_obligations.window_size) or 10
    local _, hist = git({ "log", "--first-parent", "--format=%H%x1f%(trailers:key=Carried,valueonly,separator=%x1e)", BASE })
    local fired = 0
    for _, b in ipairs(backlogs) do
        local name = tostring(b.name)
        local stage = tostring(b.stage or "gentle")
        local counter = COUNTERS[name]
        local k, paid, waived, silent_n, oldest = 0, 0, 0, 0, nil
        for _, row in ipairs(lines(hist)) do
            if k >= W then break end
            local sha, tr = row:match("^(%x+)\31(.*)$")
            for entry in ((tr or "") .. "\30"):gmatch("(.-)\30") do
                local bn, state = text.trim(entry):match("^(%S+)%s+(%S+)")
                if bn == name and (state == "paid" or state == "waived" or state == "due") then
                    k = k + 1; oldest = sha
                    if state == "paid" then paid = paid + 1
                    elseif state == "waived" then waived = waived + 1
                    else silent_n = silent_n + 1 end
                    break
                end
            end
        end
        if not counter then
            out.line("burndown:" .. name .. ":count=unsupported:stage=" .. stage .. ":window=" .. k .. ":paid=" .. paid ..
                ":waived=" .. waived .. ":silent=" .. silent_n .. ":trigger=clear")
        else
            local n_end = #counter(BASE, b)
            local n_start = n_end
            if oldest then
                local has_parent = git({ "rev-parse", "--verify", "--quiet", oldest .. "^1" })
                if has_parent then n_start = #counter(oldest .. "^1", b) end
            end
            local trig = (k >= W and n_end >= n_start and (stage == "advisory" or stage == "gentle")) and "fired" or "clear"
            if trig == "fired" then fired = fired + 1 end
            out.line("burndown:" .. name .. ":count=" .. n_end .. ":stage=" .. stage .. ":window=" .. k .. ":paid=" .. paid ..
                ":waived=" .. waived .. ":silent=" .. silent_n .. ":trigger=" .. trig)
            if trig == "fired" then
                log.raw("  " .. name .. ": the counter did not descend across the last " .. W .. " due integrations (" .. n_start ..
                    " -> " .. n_end .. "). Propose the next stage to the operator as one plain ask with these numbers (carried_obligations.governance).")
            end
        end
    end
    verdict.ok("carried-burndown", "backlogs=" .. #backlogs .. " fired=" .. fired)
end

local function line_count(path)
    local ok_r, c = pcall(fs.read, path)
    if not ok_r then return nil end
    local _, n = c:gsub("\n", "") -- newline count, as `wc -l` counts
    return n
end

local function ref_order()
    local name = env.get("TILLANDSIAS_CARRIED_REF")
    if not name or name == "" then
        local _, b = git({ "rev-parse", "--abbrev-ref", "HEAD" })
        name = text.trim(b)
    end
    return tonumber(name:match("work/(%d+)%-") or "") or 0
end

-- ORDER 1589-hm2r. JUDGE A FRESH SNAPSHOT, OR SAY HOW OLD IT IS. taken-by
-- reads refs/remotes/origin/work/*, which is only as new as this clone's last
-- fetch. Measured: work/1585-hb8w was created on GitHub at 06:33:30Z, yoga had
-- fetched at 06:33:23Z, and the guard ran at 06:45 on that snapshot, so it
-- offered check-litmus-yaml-parses.sh, which hb8w already ported: two hosts
-- ported the same item. So the work refs are fetched (and pruned, in that
-- namespace only) right before they are judged, and every taken-by and offer
-- line says which snapshot it judged: snapshot=<iso> when the fetch
-- succeeded, snapshot=stale:<age> when it could not fetch (offline, no
-- origin), the age read from the newest remote-tracking update in the reflog.
-- TILLANDSIAS_CARRIED_NO_FETCH=1 skips the fetch (the fixture's pre-snapshot
-- control and an offline host); the line then says stale.
local SNAPSHOT
local function snapshot()
    if SNAPSHOT then return SNAPSHOT end
    if env.get("TILLANDSIAS_CARRIED_NO_FETCH") ~= "1" then
        local r = proc.run({ argv = { "git", "fetch", "--quiet", "--prune", "origin",
            "+refs/heads/work/*:refs/remotes/origin/work/*",
            -- BEGIN-1607-FETCH
            -- 1607-8bq5: the mirror's diverged markers (1606-25nf), into a
            -- namespace of their own, pruned with the work refs.
            "+refs/tillandsias/diverged/*:refs/remotes/origin-diverged/*",
            -- END-1607-FETCH
        }, timeout_ms = 60000 })
        if r.status == "exited" and r.code == 0 then
            -- time.iso_utc() is the compact 20261011t082608z; print ISO-8601.
            local c = time.iso_utc()
            local y, mo, d, h, mi, s = c:match("^(%d%d%d%d)(%d%d)(%d%d)[tT](%d%d)(%d%d)(%d%d)")
            SNAPSHOT = y and string.format("%s-%s-%sT%s:%s:%sZ", y, mo, d, h, mi, s) or c
            return SNAPSHOT
        end
    end
    -- How old is what we have? The newest reflog entry among the remote-
    -- tracking refs records the last fetch that moved one (reflogs are on by
    -- default in a non-bare clone); "@{<unix>}" with --date=unix.
    local newest = 0
    local _, refs = git({ "for-each-ref", "--format=%(refname)", "refs/remotes/origin/" })
    for _, ref in ipairs(lines(refs)) do
        local _, lg = git({ "reflog", "show", "--date=unix", "-n", "1", ref })
        local t = tonumber(lg:match("@{(%d+)}") or "")
        if t and t > newest then newest = t end
    end
    if newest == 0 then
        SNAPSHOT = "stale:unknown"
    else
        local age = math.floor(time.now_ms() / 1000) - newest
        if age < 0 then age = 0 end
        SNAPSHOT = string.format("stale:%dh%02dm", math.floor(age / 3600), math.floor((age % 3600) / 60))
    end
    return SNAPSHOT
end
-- ORDER 2754-h4s3. A REF WHOSE PR IS CLOSED TAKES NOTHING. taken-by keyed on
-- the ref alone, so a branch kept after its PR was closed (draft #1334,
-- work/2221-rfaa, closed with a tombstone naming its successor; deleting a
-- remote ref needs the operator) blocked the port it once carried for ever,
-- and the successor could only pass with a conflict waiver. ONE call per run,
-- made only when some ref would take an item, naming only those refs: a
-- GraphQL query with one `pullRequests(headRefName:)` alias per ref.
-- Measured on yoga 2026-12-10: per-ref `gh pr view` cost ~13 s a run; `gh pr
-- list --state all` read all 2233 PRs in 10.6 s; `--search head:work/` stops
-- at the search API's 1000-result cap (silently partial); the aliased query
-- answered in 0.54 s. A ref with any OPEN PR (a draft included) takes, as
-- before; one whose PRs are all CLOSED/MERGED takes nothing (stderr:
-- `taken-by-skipped:<ref>:pr-<state>`). No PR, no gh, offline, any error:
-- today's behaviour, it takes — an unknown never frees an item. gh hangs on a
-- locked login keyring, so the call has a hard 10 s timeout; on timeout or
-- error every ref takes and stderr says `taken-by-pr-state-unknown:<cause>`.
-- TILLANDSIAS_CARRIED_GH names the gh to run (the fixture's stub).
-- Returns ref -> "OPEN" | "CLOSED" | "MERGED" | "" (no PR), or nil (unknown).
local function pr_states_for(names)
    if #names == 0 then return {} end
    local gh = env.get("TILLANDSIAS_CARRIED_GH")
    if gh == nil or gh == "" then gh = "gh" end
    local genv = {}
    for _, k in ipairs({ "PATH", "HOME", "GH_CONFIG_DIR", "XDG_CONFIG_HOME" }) do
        local v = env.get(k)
        if v and v ~= "" then genv[k] = v end
    end
    local parts = {}
    for i, n in ipairs(names) do
        -- refs are git ref names: no quote or backslash can occur in them.
        parts[#parts + 1] = string.format('r%d:pullRequests(headRefName:"%s",first:20){nodes{state}}', i, n)
    end
    local q = "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){"
        .. table.concat(parts, " ") .. "}}"
    local ok, r = pcall(proc.run, { argv = { gh, "api", "graphql",
        "-F", "owner={owner}", "-F", "name={repo}", "-f", "query=" .. q,
        "--jq", '.data.repository | to_entries[] | "\\(.key) \\([.value.nodes[].state] | join(","))"' },
        env = genv, timeout_ms = 10000 })
    local cause
    if not ok or not r then cause = "gh-not-runnable"
    elseif r.status ~= "exited" then cause = "gh-" .. tostring(r.status)
    elseif r.code ~= 0 then cause = "gh-exit-" .. tostring(r.code)
    end
    if cause then
        log.raw("  taken-by-pr-state-unknown:" .. cause .. " (2754-h4s3: every ref takes, as before)\n")
        return nil
    end
    local states = {}
    for _, l in ipairs(lines(r.stdout or "")) do
        local i, sts = l:match("^r(%d+) ?(.*)$")
        local n = i and names[tonumber(i)]
        if n then
            local st = ""
            for s in (sts or ""):gmatch("%u+") do
                if s == "OPEN" then st = "OPEN" elseif st == "" or st == "MERGED" then st = s end
            end
            states[n] = st
        end
    end
    return states
end


-- Items another open work ref already deletes (ported or retired there): one
-- `git diff --name-only --diff-filter=D merge-base..tip` per origin/work/*
-- ref not yet contained in BASE. Measured 2026-10-10: two hosts ported the
-- same offered item half a day after the rule went live. Computed only when
-- a backlog is due.
local taken_cache
local function taken_items()
    if taken_cache then return taken_cache end
    taken_cache = {}
    snapshot() -- 1589-hm2r: refresh the work refs before judging them
    -- This change's own ref, once pushed, deletes what this change pays: it is
    -- never "another" ref (by name, or because HEAD already contains its tip).
    local own = env.get("TILLANDSIAS_CARRIED_REF")
    if not own or own == "" then
        local _, b = git({ "rev-parse", "--abbrev-ref", "HEAD" })
        own = text.trim(b)
    end
    -- BEGIN-1607-DIVERGED
    -- ORDER 1607-8bq5. A WORK REF THE MIRROR MARKS DIVERGED IS NOT EVIDENCE.
    -- The mirror publishes refs/tillandsias/diverged/<ref> (1606-25nf) for a
    -- work ref whose exported tip it could not prove upstream holds: un-relayed
    -- work, or a rewrite with no twin history. Measured 2026-10-11: the mirror
    -- served work/1590-j20f at a tip upstream had abandoned (337dc0df9 landed),
    -- and this guard reported it as taking an item. A marked ref is neither
    -- counted nor silently skipped: it is printed for a person to read.
    local diverged = {}
    local _, dref = git({ "for-each-ref", "--format=%(refname)", "refs/remotes/origin-diverged/" })
    for _, d in ipairs(lines(dref)) do
        diverged[(d:gsub("^refs/remotes/origin%-diverged/", ""))] = true
    end
    -- END-1607-DIVERGED
    local pending = {} -- 2754-h4s3: { ref, items } in ref order, judged after the loop
    local _, refs = git({ "for-each-ref", "--format=%(refname:short)", "refs/remotes/origin/work/" })
    -- ORDER 2911-fmid. Which refs BASE does not contain, asked once for all of
    -- them: a merge-base process or two per ref, over 807 refs, took most of 72 s.
    -- When git cannot answer, `unmerged` stays nil and each ref is asked on its
    -- own: an empty set would say that no ref takes anything.
    local unmerged
    local ok_um, um = git({ "for-each-ref", "--format=%(refname:short)", "--no-merged=" .. BASE, "refs/remotes/origin/work/" })
    if ok_um then
        unmerged = {}
        for _, ref in ipairs(lines(um)) do unmerged[ref] = true end
    end
    for _, ref in ipairs(lines(refs)) do
        -- BEGIN-1607-SKIP
        local name = ref:gsub("^origin/", "")
        if diverged[name] then
            log.raw("  taken-by-unknown:" .. name .. ":diverged (the mirror could not prove upstream holds this tip; 1607-8bq5) snapshot=" .. snapshot())
        else
        -- END-1607-SKIP
        local mine = ref == "origin/" .. own
        local merged
        if unmerged then merged = not unmerged[ref]
        else merged = git({ "merge-base", "--is-ancestor", ref, BASE }) end
        -- 2911-fmid: the 2122-hv95 question first. A ref none of whose own commits
        -- deletes a file takes nothing, and that is most of them. A ref HEAD
        -- contains has no commit of its own, so it needs no test here.
        local own_del = ""
        if not merged and not mine then
            local _, d = git({ "log", "--format=", "--name-only", "--diff-filter=D", HEAD .. ".." .. ref })
            own_del = d
        end
        if text.trim(own_del) ~= "" then
            -- ORDER 2044-kx7e. Diff from merge-base(HEAD, ref), not (BASE,
            -- ref): a ref STACKED ON this change contains this change's own
            -- deletions, and from BASE it reported them as taking the item
            -- this change pays (#1002 evicted 2026-11-08). From its merge-base
            -- with HEAD a descendant contributes only what it deletes after
            -- HEAD, and an unrelated ref, whose merge-base with HEAD is at or
            -- before BASE, is judged exactly as before.
            local _, mbr = git({ "merge-base", HEAD, ref })
            mbr = text.trim(mbr)
            if mbr ~= "" then
                local _, del = git({ "diff", "--name-only", "--diff-filter=D", mbr, ref })
                -- ORDER 2122-hv95. ONE PAYMENT, ONE COMMIT. When both refs
                -- later merge newer trunk, merge-base --all(HEAD, ref) has two
                -- answers and git may pick the trunk one, from which our OWN
                -- inherited deletion shows again (#1149/#1150/#1152 evicted by
                -- #1156, 2026-11-19). A deletion is the other ref's only if a
                -- commit HEAD does not already contain performs it.
                local by_ref = {}
                for _, f in ipairs(lines(own_del)) do by_ref[f] = true end
                local takes = {}
                for _, f in ipairs(lines(del)) do
                    if by_ref[f] then takes[#takes + 1] = f end
                end
                -- 2754-h4s3: held until every ref is read, then one PR query.
                local rname = (ref:gsub("^origin/", ""))  -- not `name`: the 1607 cut removes it
                if #takes > 0 then pending[#pending + 1] = { ref = rname, items = takes } end
            end
        end
        -- BEGIN-1607-SKIP-END
        end
        -- END-1607-SKIP-END
    end
    local names = {}
    for _, p in ipairs(pending) do names[#names + 1] = p.ref end
    local states = pr_states_for(names) or {}
    for _, p in ipairs(pending) do
        local st = states[p.ref] or ""
        if st == "CLOSED" or st == "MERGED" then
            log.raw("  taken-by-skipped:" .. p.ref .. ":pr-" .. st:lower() .. " (2754-h4s3) snapshot=" .. snapshot() .. "\n")
        else
            for _, f in ipairs(p.items) do
                if not taken_cache[f] then taken_cache[f] = p.ref end
            end
        end
    end
    return taken_cache
end

-- A WRAPPER is sized as what it execs: check-macos-only-sources-verified.sh
-- is 4 lines that `exec` the 450-line, unported windows-only sibling, so it
-- cannot be ported alone (measured by the Mac, 2026-10-10). A candidate whose
-- code lines `exec` a scripts/*.sh is given its callee's size, and when that
-- puts it over the ceiling it is skipped with `wrapper-of:<callee>`.
local function wrapper_callee(path)
    local ok_r, c = pcall(fs.read, path)
    if not ok_r then return nil end
    for _, l in ipairs(text.lines(c)) do
        if not l:match("^%s*#") then
            local callee = l:match("^%s*exec%s.-([%w%-_.]+%.sh)")
            if callee and fs.exists("scripts/" .. callee) and "scripts/" .. callee ~= path then return "scripts/" .. callee end
        end
    end
    return nil
end

-- ORDER 2470-jqnv. AN ITEM AN OPEN ROW BLOCKS IS NOT IN REACH.
-- scripts/portability/shell-to-lua-blocked.txt names, one `<path> <order>` per
-- line, an item whose port an OPEN plan row blocks (2469-qigv: the Lua door
-- refuses test-reset-flags-are-accepted.sh's inert --reset-guest probe). Until
-- this, the obligation offered that same item to every change in its area and
-- each needed the same blocked-by waiver. An item is skipped only while the
-- plan binary answers its order with an OPEN status; once the row closes it is
-- offered again, so the list is never a permanent exemption. An order the plan
-- cannot answer (no binary, unknown order) blocks NOTHING and says so: a
-- lookup failure must not quietly hide work.
local CLOSED = { implemented = true, verified = true, completed = true, done = true, obsoleted = true, obsolete = true }
local blocked_cache
local function blocked_items()
    if blocked_cache then return blocked_cache end
    blocked_cache = {}
    local ok, listing = git({ "show", HEAD .. ":scripts/portability/shell-to-lua-blocked.txt" })
    if not ok then return blocked_cache end
    local plan = named_plan_bin()
    if not plan or plan == "" then plan = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
    for _, l in ipairs(lines(listing)) do
        local path, order = l:match("^%s*([^#%s]%S*)%s+(%d+%-%w+)%s*$")
        if path then
            local st = nil
            if plan and plan ~= "" then
                local r = proc.run({ argv = { plan, "status", order }, timeout_ms = 60000 })
                if r.status == "exited" and r.code == 0 then
                    st = text.trim(r.stdout or ""):match("^%S+\t(%S+)")
                end
            end
            if not st then
                log.raw("  blocked-unknown:" .. order .. " " .. path .. " (the plan could not answer the order's status; offered as usual)")
            elseif CLOSED[st] then
                log.raw("  blocked-closed:" .. order .. " " .. path .. " (" .. st .. "; offered again)")
            else
                blocked_cache[path] = order .. ":" .. st
            end
        end
    end
    return blocked_cache
end

local function candidates(pop, ceiling)
    local items = {}
    local taken = taken_items()
    local blocked = blocked_items()
    for _, f in ipairs(pop) do
        local n = line_count(f:match("^([^:]+)") or f)
        local callee = n and n <= ceiling and wrapper_callee(f) or nil
        if callee then
            local cn = line_count(callee) or 0
            if cn > n then n = cn end
            if n > ceiling then log.raw("  wrapper-of:" .. callee .. " " .. f .. " (sized as its callee, " .. cn .. " lines)") end
        end
        if n and n <= ceiling and taken[f] then
            log.raw("  taken-by:" .. taken[f] .. " " .. f .. " snapshot=" .. snapshot())
        elseif n and n <= ceiling and blocked[f] then
            log.raw("  blocked-by:" .. blocked[f] .. " " .. f .. " (2470-jqnv: an open row blocks its port)")
        elseif n and n <= ceiling then
            items[#items + 1] = { f, n, f:match("^scripts/test%-") and 1 or 0 }
        end
    end
    table.sort(items, function(a, b)
        if a[3] ~= b[3] then return a[3] < b[3] end
        if a[2] ~= b[2] then return a[2] < b[2] end
        return a[1] < b[1]
    end)
    local top = {}
    for i = 1, math.min(5, #items) do top[i] = items[i] end
    return top
end

-- ORDER 2524-mbnd. The MODULE-BOUND scripts of the modules this change touches, as
-- offers, then the listed scripts it edits and the first it retires; nil when the backlog names no table, or the merge base has none (then
-- the whole backlog is offered, as before). The table is read at the merge base,
-- so a change cannot edit itself out of a module. Only a top-level script is
-- offered: retiring a nested one would not pay.
local function module_offers(b, area)
    if type(b.module_table) ~= "string" then return nil end
    local ok, tbl = git({ "show", MERGE_BASE .. ":" .. b.module_table })
    if not ok then
        log.raw("  module-table-unreadable:" .. b.module_table .. " (the whole backlog is offered)")
        return nil
    end
    local touched, edits = {}, {}
    for _, path in ipairs(changed) do
        edits[path] = true
        for _, g in ipairs(area) do
            if path:match(glob_to_pattern(g)) then touched[path] = true end
        end
    end
    local mods, cur, edited, retired = {}, nil, {}, nil
    for _, l in ipairs(lines(tbl)) do
        if l:match("^### ") then
            cur = { bound = {}, hit = false }
            mods[#mods + 1] = cur
        end
        local f, class = l:match("^|%s*(%S+%.sh)%s*|.*|%s*([%u%-]+)%s*|%s*$")
        if cur and f then
            if class == "MODULE-BOUND" then cur.bound[#cur.bound + 1] = f end
            if edits[f] and class ~= "KEEP-SHELL" then
                cur.hit = true
                if fs.exists(f) then edited[#edited + 1] = f else retired = retired or f end
            end
            local stem = f:match("([^/]+)%.sh$")
            for _, p in ipairs({ "scripts/lua/" .. stem .. ".lua", "scripts/lua/test-" .. stem .. ".lua", "scripts/test-" .. stem .. ".sh" }) do
                if touched[p] then cur.hit = true end
            end
        end
    end
    local boot = {}
    local _, allow = git({ "show", HEAD .. ":" .. tostring(b.population_excludes) })
    for _, l in ipairs(lines(allow)) do boot[l:match("^%s*(%S+)") or ""] = true end
    local offers = {}
    for _, m in ipairs(mods) do
        for _, f in ipairs(m.hit and m.bound or {}) do
            if f:match("^scripts/[^/]+$") and not boot[f] and fs.exists(f) then offers[#offers + 1] = f end
        end
    end
    -- A script renamed to another .sh is not retired.
    local _, new = git({ "diff", "--name-only", "--no-renames", "--diff-filter=A", BASE .. "..." .. HEAD, "--", "*.sh" })
    if #lines(new) > 0 then retired = nil end
    return offers, edited, retired
end

-- ── judge each backlog ─────────────────────────────────────────────────────
local n_due, silent = 0, {}
local paid_taken -- "<ref>:<item>" of the first paid item another open ref already deletes
for _, b in ipairs(backlogs) do
    local name = tostring(b.name)
    local area = type(b.area) == "table" and b.area or {}
    local counter = COUNTERS[name]
    local touched = in_area(area)
    local offers, edited, retired = module_offers(b, area)
    if edited then touched = edited[1] or touched or retired end
    local ceiling = tonumber(b.item_ceiling_lines) or 150
    if not touched then
        out.line("carried:" .. name .. ":not-due")
    elseif not counter then
        out.line("carried:" .. name .. ":unsupported-counter")
        log.raw("  " .. name .. ": this guard has no counter for it; it judges only " .. table.concat({ "shell-to-lua", "forge-helper-shell" }, ","))
    else
        local owed = true
        -- At the MERGE BASE, never the base ref's tip: the diff (BASE...HEAD)
        -- is already the change's own, and a trunk that landed other ports
        -- since this change branched would otherwise read as this change
        -- paying nothing (measured on this guard's own change, 2026-10-10).
        local base_pop, head_pop = counter(MERGE_BASE, b), counter(HEAD, b)
        local head_set = {}
        for _, f in ipairs(head_pop) do head_set[f] = true end
        local removed_all = {}
        for _, f in ipairs(base_pop) do if not head_set[f] then removed_all[#removed_all + 1] = f end end
        local removed = removed_all[1]
        -- 1589-hm2r (measured by yoga): taken-by used to filter only the
        -- OFFER, so a port duplicating another open work ref read as paid.
        -- After the refresh, an item another open ref already deletes is not
        -- this change's to pay with, unless the change carries a waiver.
        -- 2240-bkdb: EVERY removed item is judged, not only the first. #1379
        -- removed three; the first was free, so it read as paid while a later
        -- one duplicated #1376. The refusal and its waiver name the TAKEN item.
        local paid_by = nil
        if #head_pop < #base_pop and removed then
            local taken = taken_items()
            for _, f in ipairs(removed_all) do
                if taken[f] then paid_by = taken[f]; removed = f; break end
            end
        end
        if paid_by and not waivers[name] then
            paid_taken = paid_taken or (paid_by .. ":" .. removed)
            log.raw("  " .. removed .. " is already deleted by another open work ref (" .. paid_by .. ", snapshot=" .. snapshot() ..
                "): two changes paid with the same item. Land one; on this one write `Carried-Waiver: " .. name ..
                " conflict:" .. removed .. " (#<pr>)` in the message's last paragraph.")
            -- 2152-t5p9: the waiver as its OWN line, at column 0, keyed by the
            -- BACKLOG name. land-queue copies the first such line into its
            -- eviction hint; without it the queue fell back to the verdict's
            -- third field and told people to write `Carried-Waiver:
            -- paid-but-taken-by <reason>`, which no backlog answers to.
            log.raw("Carried-Waiver: " .. name .. " conflict:" .. removed .. " (#<pr>)")
        elseif #head_pop < #base_pop and removed and not paid_by then
            out.line("carried:" .. name .. ":paid:" .. removed)
        elseif name == "shell-to-lua" and #head_pop <= #base_pop and retired_uncounted(MERGE_BASE, HEAD, b) then
            out.line("carried:" .. name .. ":paid:retired-uncounted:" .. retired_uncounted(MERGE_BASE, HEAD, b))
        elseif retired and not paid_by then
            out.line("carried:" .. name .. ":paid:retired-listed:" .. retired)
        elseif waivers[name] then
            out.line("carried:" .. name .. ":waived:" .. waivers[name])
        else
            local top = candidates(offers or head_pop, ceiling)
            local own_item
            for _, f in ipairs(edited or {}) do
                if not own_item and not taken_items()[f] and not blocked_items()[f] then own_item = { f, line_count(f) or 0 } end
            end
            if own_item then
                for i = #top, 1, -1 do if top[i][1] == own_item[1] then table.remove(top, i) end end
                table.insert(top, 1, own_item)
            end
            if #top == 0 and offers then
                owed = false
                out.line("carried:" .. name .. ":not-due")
            elseif #top == 0 then
                out.line("carried:" .. name .. ":due:(no item at or under " .. ceiling .. " lines)")
                log.raw("  nothing in reach (every small item is taken or none exists): write `Carried-Waiver: " .. name .. " no-item-in-reach` in the message's last paragraph")
            else
                local pick = own_item or top[(ref_order() % #top) + 1]
                out.line("carried:" .. name .. ":due:" .. pick[1] .. " (" .. pick[2] .. " lines)")
                log.raw("  " .. name .. " is DUE: this change touches its area (" .. touched .. ") and neither pays an item nor waives.")
                log.raw("  candidates (smallest existing items at or under " .. ceiling .. " lines; the offered one is picked by the work ref's order) snapshot=" .. snapshot() .. ":")
                for _, c in ipairs(top) do log.raw("    " .. c[1] .. " (" .. c[2] .. " lines)") end
                log.raw("  pay it: port one to scripts/lua/ on `tillandsias-plan script run`, delete the .sh, lower both floors with check-shell-ratchet.lua --dump-floors;")
                -- 2263-6xsp: every new port declares what it reads.
                log.raw("  a ported test fixture declares its inputs: `-- inputs: <paths>` in its header (gate-changed.sh --check-declared holds it honest), unless it scans the live tree;")
                log.raw("  or put this trailer on any commit in the change, in the message's LAST paragraph next to Co-Authored-By (git reads trailers only there); one line; reasons too-big:<item>:<lines>, blocked-by:<order> (ONLY if that row really blocks this work, 2720-4w7t), no-item-in-reach, conflict:<work-ref>, uncounted-item:<path>, or otherwise a free-text reason that states the situation, which counts the same:")
                log.raw("Carried-Waiver: " .. name .. " <reason>")
            end
            if owed and unparsed[name] then
                log.raw("  waiver present but not a trailer: move it to the last paragraph — " .. unparsed[name])
            end
            local stage = tostring(b.stage or "gentle")
            if owed and (stage == "gentle" or stage == "enforced") then silent[#silent + 1] = name end
        end
        if owed then n_due = n_due + 1 end
    end
end

if paid_taken then
    verdict.emit("refused:carried:paid-but-taken-by:" .. paid_taken, 1,
        "  a refusal on every push, not only at landing: the waiver line above clears it (1589-hm2r).")
end
if LANDING and #silent > 0 and unparsed[silent[1]] then
    verdict.emit("violation:carried:" .. silent[1] .. ":waiver-not-a-trailer", 1,
        "  waiver present but not a trailer: move it to the last paragraph (git reads trailers only from a message's last paragraph): " .. unparsed[silent[1]])
end
if LANDING and #silent > 0 then
    verdict.emit("violation:carried:" .. silent[1] .. ":silent", 1,
        "  a due change landed with neither a ported item nor a `Carried-Waiver: " .. silent[1] ..
        " <reason>` trailer (methodology/convergence.yaml carried_obligations, stage gentle).")
end
-- The counter of every backlog this guard can count, at HEAD, on every run:
-- the one integer the convergence counter clause asks to see on each --check.
local counts = {}
for _, b in ipairs(backlogs) do
    local c = COUNTERS[tostring(b.name)]
    if c then counts[#counts + 1] = tostring(b.name) .. ":" .. #c(HEAD, b) end
end
verdict.ok("carried-obligations", "backlogs=" .. #backlogs .. " due=" .. n_due .. " silent=" .. #silent ..
    (#counts > 0 and (" counter=" .. table.concat(counts, ",")) or ""))
