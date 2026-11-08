-- @env PATH HOME PWD TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:1144-jfr5, order:2041-i3nk
--
-- check-stale-ready-rows.lua — FIRST PASS of the stale-ready-row
-- reconciliation. Ported from check-stale-ready-rows.sh (shell-to-lua, paid by
-- 2041-i3nk); flags, output grammar and exit codes are unchanged.
--
-- A landed commit whose SUBJECT cites <order> as work — fix(<order>),
-- feat(<order>), close(<order>), test(<order>), record(<order>), style, docs,
-- refactor — while <order> still folds `ready` is a staleness CANDIDATE:
-- somebody believed they were working that row and the row was never moved.
-- MEASURED 2026-09-13: 1127-apa8 sat ready after e357f3f87
-- "fix(1125-wi4d, 1126-w8rq, 1127-apa8)" landed, and two hosts each spent a
-- cycle re-verifying it. No owned_files heuristic, no false positives from a
-- commit that merely edited a file a row mentions; the fuzzier owned_files
-- pass the row also asks for is not built here.
--
-- A candidate is SURFACED, never closed: a commit can cite three orders and
-- complete two (e357f3f87 did exactly that).
--
-- NEGATIVE CONTROLS, pinned by scripts/test-stale-ready-rows.sh: claim(<order>)
-- and file(<order>) are not work citations; an order mentioned only in a
-- commit BODY or without the (<order>) shape is not a candidate; an order that
-- does not fold ready is never reported.
--
-- USAGE  tillandsias-plan script run scripts/lua/check-stale-ready-rows.lua --
--          [--ref <rev>] [--orders-file <file>] [--repo <dir>]
--          [--siblings 'ref ref'] [--trunk <ref>]
--   --ref          history to search (default: HEAD)
--   --orders-file  lines "<order>[<TAB><packet_id>]" (default: the plan
--                  binary's `ready` output); the fixture uses this
--   --repo         run in another checkout (fixture; default: the caller's
--                  directory)
--   --siblings     space-separated refs whose unrelayed fragments may close a
--                  candidate (default: origin/osx-next origin/windows-next;
--                  "" disables)
--   --trunk        the ref those fragments are diffed against (origin/linux-next)
-- OUTPUT
--   stale-candidate:<order>:<n-commits>:<newest-sha>                     one per candidate
--   stale-candidate:<order>:<n-commits>:<newest-sha>:closed-on:<branch>  the packet carries a
--       terminal status in that sibling's unrelayed fragments — relay it, never hand it
--   ok:stale-ready-rows:<candidates>/<ready-rows>:pass=cites-order
-- Exit 0 always — advisory. Exit 2 on usage.
--
-- Every git and file read runs with cwd = the repo, explicitly: outside a
-- checkout the runtime would run a child in the plan binary's own checkout.
-- Files are read with cat because fs.read is confined to this repository.

local function usage(msg)
    io.stderr:write(msg .. "\n")
    verdict.emit("usage:stale-ready-rows", 2)
end

local ref, orders_file, repo = "HEAD", "", env.get("PWD") or ""
local siblings, trunk = "origin/osx-next origin/windows-next", "origin/linux-next"
local argv = arg or {}
local i = 1
while i <= #argv do
    local a, v = argv[i], argv[i + 1]
    if a == "--ref" and v then ref = v
    elseif a == "--orders-file" and v then orders_file = v
    elseif a == "--repo" and v then repo = v
    elseif a == "--siblings" and v then siblings = v
    elseif a == "--trunk" and v then trunk = v
    else usage("usage: check-stale-ready-rows.lua [--ref rev] [--orders-file file] [--repo dir] [--siblings 'ref ref'] [--trunk ref]") end
    i = i + 2
end
if repo == "" then usage("usage: no --repo and no PWD to run in") end
if proc.run({ argv = { "test", "-d", repo } }).code ~= 0 then
    usage("usage: --repo " .. repo .. " is not a directory")
end

local function run(args, timeout)
    return proc.run({ argv = args, cwd = repo, timeout_ms = timeout or 120000 })
end
local function lines(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
    if t[#t] == "" then t[#t] = nil end
    return t
end

-- Each order line: <order>[<TAB><packet_id>]. The packet_id is what a sibling
-- branch's status fragment names, so the closed-on check needs it.
local orders = {}
if orders_file ~= "" then
    local r = run({ "cat", orders_file })
    for _, l in ipairs(lines(r.stdout)) do
        if not l:match("^%s*#") and not l:match("^%s*$") then orders[#orders + 1] = l end
    end
else
    local BIN = env.get("TILLANDSIAS_PLAN_BIN")
    if BIN == nil or BIN == "" then BIN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
    if BIN == nil or BIN == "" then BIN = "tillandsias-plan" end
    local r = run({ BIN, "ready" }, 300000)
    if r.code ~= 0 then verdict.emit("ok:stale-ready-rows:0/0:pass=cites-order:no-plan-binary", 0) end
    for _, l in ipairs(lines(r.stdout)) do
        local f = {}
        for x in (l .. "\t"):gmatch("(.-)\t") do f[#f + 1] = x end
        if f[2] == "ready" then orders[#orders + 1] = f[1] .. "\t" .. (f[3] or "") end
    end
end

-- THE CLOSURE DIRECTION (yoga, 2026-09-13): a closure recorded on a platform
-- branch is invisible to plan_next elsewhere until the relay (1140-d6ni).
-- Gather the sibling fragments trunk does not have and find a terminal
-- status per packet_id, so the candidate line can say closed-on.
local terminal = {}   -- packet_id -> first sibling that closes it
for sib in siblings:gmatch("%S+") do
    if run({ "git", "rev-parse", "--verify", "-q", sib }).code == 0 then
        local d = run({ "git", "diff", "--name-only", trunk .. "..." .. sib, "--", "plan/index.d" })
        for _, path in ipairs(lines(d.stdout)) do
            if path ~= "" then
                local s = run({ "git", "show", sib .. ":" .. path })
                local pid, f = nil, false
                for _, l in ipairs(lines(s.stdout)) do
                    local p = l:match("packet_id:%s*(%S+)%s*$")
                    if p then pid = p end
                    if l:match("^%s*field: status") then f = true end
                    local v = l:match("^%s*value: (%a+)")
                    if v == "completed" or v == "verified" or v == "archived" then
                        if f and pid and not terminal[pid] then terminal[pid] = sib end
                        f = false
                    end
                end
            end
        end
    end
end

-- One history walk, then a per-order scan of it.
local work = {}
local WORK_PREFIX = { fix = true, feat = true, close = true, test = true, record = true,
                      style = true, docs = true, refactor = true }
for _, l in ipairs(lines(run({ "git", "log", "--format=%h %s", ref }, 300000).stdout)) do
    local sha, kind, rest = l:match("^(%x+) (%l+)(%(.*)$")
    if sha and WORK_PREFIX[kind] then work[#work + 1] = { sha = sha, cite = rest:match("^%(([^)]*)%)") or rest:sub(2) } end
end

-- (<order>) or (<a>, <order>, <b>): bounded by ( , or ) so 278 never matches
-- 1278 and 1001-aaaa never matches 1001-aaaab.
-- Exactly the .sh's ERE ([^)]*[ ,])?<order>[,)] over "(<c>)": preceded by
-- ( or a space or comma, followed by , or ).
local function cites(c, order)
    local s = "(" .. c .. ")"
    local from = 1
    while true do
        local a, b = s:find(order, from, true)
        if not a then return false end
        local pre, post = s:sub(a - 1, a - 1), s:sub(b + 1, b + 1)
        if (pre == "(" or pre == " " or pre == ",") and (post == "," or post == ")") then return true end
        from = a + 1
    end
end

local candidates, rows = 0, 0
for _, line in ipairs(orders) do
    local order, pid = line:match("^([^\t]*)\t(.*)$")
    if not order then order, pid = line, "" end
    if order ~= "" then
        rows = rows + 1
        local n, newest = 0, nil
        for _, w in ipairs(work) do
            if cites(w.cite, order) then n = n + 1; newest = newest or w.sha end
        end
        if n > 0 then
            local closed = pid ~= "" and terminal[pid] or nil
            if closed then
                out.line("stale-candidate:" .. order .. ":" .. n .. ":" .. newest .. ":closed-on:" .. closed:gsub("^origin/", ""))
            else
                out.line("stale-candidate:" .. order .. ":" .. n .. ":" .. newest)
            end
            candidates = candidates + 1
        end
    end
end
verdict.emit("ok:stale-ready-rows:" .. candidates .. "/" .. rows .. ":pass=cites-order", 0)
