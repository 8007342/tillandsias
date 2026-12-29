#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:1234-zade, order:1283-tpd5, order:1611-imnj, order:2704-s7k5
--
-- test-order-citations-resolve.lua — the arms of 1234-zade's guard,
-- scripts/lua/check-order-citations-resolve.lua. Lua port of the .sh fixture.
--
-- The guard's value is catching an INVENTED SUFFIX on a real order, which reads
-- as legitimate where a bare number reads as malformed. Arm 2 is that case and
-- it has the teeth; arm 1 alone would pass a guard that only rejected odd ids.
--   1 the live tree passes, and the verdict names both counts
--   2 an invented suffix on a real order is caught, named, rc non-zero
--   3 the scratch tree is clean again once the probe is gone
--   4 an ARCHIVED order still resolves
--   5 run from outside the repo, the guard still answers a verdict
--   6 a QUOTED order declaration resolves beside an unquoted one (1283-tpd5)
--   7 without the quoted declaration the same citation fails, by name
--  10 an unfiled order at the END of a long @trace line is refused (2720-xw65)
--  11 the same line passes once it is filed;  12 CONTROL a quoted @trace claims nothing
-- Probes go in a SCRATCH tree, never in this checkout's scripts/ (1611-imnj).
--
-- Usage: tillandsias-plan script run scripts/lua/test-order-citations-resolve.lua
-- Verdict: ok:order-citations-resolve-fixture:<n> arms | violation:order-citations-resolve-fixture:<n>-failed

local NAME = "order-citations-resolve-fixture"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local G_REL = "scripts/lua/check-order-citations-resolve.lua"
local G = ROOT .. "/" .. G_REL
local ok_g, GBODY = pcall(fs.read, G_REL)
if not ok_g or not GBODY then verdict.could_not_run(NAME, "cannot read " .. G_REL) end

local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if not PLAN or PLAN == "" then verdict.could_not_run(NAME, "no plan binary") end
if PLAN:sub(1, 2) == "./" then PLAN = ROOT .. "/" .. PLAN:sub(3) end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function starts(s, p) return s:sub(1, #p) == p end

-- root "" = the repository the guard anchors on; cwd defaults to ROOT.
local function guard(root, cwd)
    local r = proc.run({ argv = { PLAN, "script", "run", G }, cwd = cwd or ROOT, timeout_ms = 120000, env = {
        PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_ORDER_CITATIONS_ROOT = root } })
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end

-- Split so this file does not contain the literal it tests for: written whole,
-- the guard matches the FIXTURE and arm 1 fails against a clean tree.
local AT, BAD = "@tr" .. "ace", "1234-" .. "zzzz"

-- 1
local o1, c1, e1 = guard("")
arm("1 the live tree resolves, verdict carries checked and declared counts",
    starts(o1, "ok:order-citations-resolve:") and o1:find("checked,", 1, true) and o1:find("declared", 1, true) and c1 == 0,
    "rc=" .. tostring(c1) .. " [" .. o1 .. "] " .. e1:sub(1, 300))

local WREL = "target/plan-scratch/order-citations-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. WREL
local R = W .. "/live"
fs.mkdir(WREL .. "/live/scripts")
proc.run({ argv = { "ln", "-s", ROOT .. "/plan", R .. "/plan" } })

-- 2
local PROBE = WREL .. "/live/scripts/order-citation-probe.sh"
fs.write(PROBE, "#!/usr/bin/env bash\n# " .. AT .. " order:" .. BAD .. ", spec:spec-traceability\ntrue\n")
local o2, c2, e2 = guard(R)
proc.run({ argv = { "rm", "-f", ROOT .. "/" .. PROBE } })
arm("2 (teeth) an INVENTED SUFFIX on a real order is caught, named, rc non-zero",
    starts(o2, "violation:order-citations-unresolvable:") and c2 ~= 0 and e2:find(BAD, 1, true) ~= nil,
    "rc=" .. tostring(c2) .. " [" .. o2 .. "]")

-- 3
local o3 = guard(R)
arm("3 removing the probe restores the clean verdict", starts(o3, "ok:order-citations-resolve:"), o3)

-- 4: the first archived order, sorted, as the .sh chose it.
local archived = {}
local ok_w, walked = pcall(fs.walk, "plan/archive")
if ok_w and walked then
    for _, f in ipairs(walked) do
        local okr, body = pcall(fs.read, f)
        if okr and body then
            for _, l in ipairs(text.lines(body)) do
                local id = l:match('^%s*%-?%s*order: "?(%d%d%d%d?%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9])"?')
                if id and not id:match("^%d%d%d%d%d") then archived[#archived + 1] = id end
            end
        end
    end
end
table.sort(archived)
if #archived == 0 then
    out.line("skip: arm 4 — no archived orders present to test with")
else
    local P2 = WREL .. "/live/scripts/order-citation-probe2.sh"
    fs.write(P2, "#!/usr/bin/env bash\n# " .. AT .. " order:" .. archived[1] .. ", spec:spec-traceability\ntrue\n")
    local o4 = guard(R)
    proc.run({ argv = { "rm", "-f", ROOT .. "/" .. P2 } })
    arm("4 an ARCHIVED order (" .. archived[1] .. ") resolves", starts(o4, "ok:order-citations-resolve:"), o4)
end

-- 5
local o5, c5 = guard("", W)
arm("5 run from outside the repo the guard still answers a verdict",
    starts(o5, "blocked:") or starts(o5, "ok:") or starts(o5, "violation:"), "rc=" .. tostring(c5) .. " [" .. o5 .. "]")

-- 6 and 7: a hermetic tree, one order declared each way, both cited.
local T = WREL .. "/tree"
fs.mkdir(T .. "/scripts"); fs.mkdir(T .. "/plan/index.d"); fs.mkdir(T .. "/plan/archive")
local idx = { "plan_index:", "  steps:", "    - packet_id: u", "      order: 1998-uuuu" }
-- The guard carries its own @trace citations; declare them so only the two below are under test.
local own, seen = {}, {}
for id in GBODY:gmatch("order:(%d%d%d%d?%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9])") do
    if not seen[id] then seen[id] = true; own[#own + 1] = id end
end
for _, id in ipairs(own) do idx[#idx + 1] = "    - packet_id: own"; idx[#idx + 1] = "      order: " .. id end
fs.write(T .. "/plan/index.yaml", table.concat(idx, "\n") .. "\n")
fs.write(T .. "/plan/index.d/q.yaml", 'packets:\n  - packet_id: q\n    order: "1999-qqqq"\n')
fs.write(T .. "/scripts/cite.sh", "# " .. AT .. " order:1998-" .. "uuuu\n# " .. AT .. " order:1999-" .. "qqqq\n")
local o6, c6 = guard(ROOT .. "/" .. T)
arm("6 a QUOTED order declaration resolves beside an unquoted one",
    starts(o6, "ok:order-citations-resolve:") and c6 == 0, "rc=" .. tostring(c6) .. " [" .. o6 .. "]")
proc.run({ argv = { "rm", "-f", ROOT .. "/" .. T .. "/plan/index.d/q.yaml" } })
local _, c7, e7 = guard(ROOT .. "/" .. T)
arm("7 without the quoted declaration the citation is unresolvable, by name",
    c7 ~= 0 and e7:find("1999-qqqq", 1, true) ~= nil, "rc=" .. tostring(c7) .. " " .. e7:sub(1, 300))

-- 10-12 (2720-xw65): EVERY order on an @trace line is a citation, not only the ones
-- within 60 characters of @trace. #2160 landed `@trace spec:..., order:783-xyk5, ...
-- (eight orders), order:2717-7v6d` with 2717-7v6d unfiled, and the guard saw only the
-- first three. The tail order here sits past that window.
local function tree2(name, declare_tail)
    local D = WREL .. "/" .. name
    fs.mkdir(D .. "/scripts"); fs.mkdir(D .. "/plan/index.d"); fs.mkdir(D .. "/plan/archive")
    local ix = {}
    for _, l in ipairs(idx) do ix[#ix + 1] = l end
    if declare_tail then ix[#ix + 1] = "    - packet_id: tail"; ix[#ix + 1] = "      order: 2001-tlex" end
    fs.write(D .. "/plan/index.yaml", table.concat(ix, "\n") .. "\n")
    local U = "order:1998-" .. "uuuu, "
    fs.write(D .. "/scripts/long.sh", "# " .. AT .. " spec:spec-traceability, " .. U .. U .. U .. U .. "order:2001-" .. "tlex\n")
    return ROOT .. "/" .. D
end
local o10, c10, e10 = guard(tree2("long-unfiled", false))
arm("10 (teeth) an unfiled order at the END of a long @trace line is refused, by name",
    c10 ~= 0 and e10:find("2001-tlex", 1, true) ~= nil, "rc=" .. tostring(c10) .. " [" .. o10 .. "] " .. e10:sub(1, 200))
local o11, c11 = guard(tree2("long-filed", true))
arm("11 the same line passes once that order is filed", c11 == 0 and starts(o11, "ok:order-citations-resolve:"), "rc=" .. tostring(c11) .. " [" .. o11 .. "]")
-- 12 CONTROL: @trace inside a quoted string, an unfiled order after the quote, is not
-- a citation (the window stops at a quote, per hop).
local D12 = WREL .. "/quoted"
fs.mkdir(D12 .. "/scripts"); fs.mkdir(D12 .. "/plan/index.d"); fs.mkdir(D12 .. "/plan/archive")
fs.write(D12 .. "/plan/index.yaml", table.concat(idx, "\n") .. "\n")
fs.write(D12 .. "/scripts/quoted.lua", 'log("' .. AT .. '", "x", "order:2002-' .. 'ctlz")\n')
local o12, c12 = guard(ROOT .. "/" .. D12)
arm("12 CONTROL an @trace inside a quoted string claims no order after the quote", c12 == 0, "rc=" .. tostring(c12) .. " [" .. o12 .. "]")

-- 8 and 9 (2704-s7k5): a citation filed on an OPEN work ref is pending, not
-- invented. A hermetic git repo whose trunk declares only the guard's own
-- citations, and a refs/remotes/origin/work/* ref whose fragment files 2000-pppp.
local P = WREL .. "/pend"
local PA = ROOT .. "/" .. P
fs.mkdir(P .. "/scripts"); fs.mkdir(P .. "/plan/index.d"); fs.mkdir(P .. "/plan/archive")
fs.write(P .. "/plan/index.yaml", table.concat(idx, "\n") .. "\n")
local function pg(...)
    local argv = { "git", "-C", PA, "-c", "user.name=fixture", "-c", "user.email=fixture@invalid", ... }
    return proc.run({ argv = argv, timeout_ms = 30000, env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
end
pg("init", "-q")
pg("add", "-A"); pg("commit", "-q", "-m", "trunk")
pg("checkout", "-q", "-b", "filing")
fs.write(P .. "/plan/index.d/p.yaml", "packets:\n  - packet_id: p\n    order: 2000-pppp\n")
pg("add", "-A"); pg("commit", "-q", "-m", "filing")
pg("update-ref", "refs/remotes/origin/work/2000-pppp", "HEAD")
pg("checkout", "-q", "-")
proc.run({ argv = { "rm", "-f", PA .. "/plan/index.d/p.yaml" } })
fs.write(P .. "/scripts/cite.sh", "# " .. AT .. " order:2000-" .. "pppp\n")
local o8, c8, e8 = guard(PA, PA)
arm("8 a citation filed only on an open work ref is blocked:citation-pending naming the ref (exit 2), never a violation",
    o8 == "blocked:citation-pending:2000-pppp:work/2000-pppp" and c8 == 2,
    "rc=" .. tostring(c8) .. " [" .. o8 .. "] " .. e8:sub(1, 300))
fs.write(P .. "/scripts/cite.sh", "# " .. AT .. " order:2000-" .. "pppp\n# " .. AT .. " order:2001-" .. "nnnn\n")
local o9, c9, e9 = guard(PA, PA)
arm("9 beside a pending citation, one found nowhere is still a violation, by name",
    starts(o9, "violation:order-citations-unresolvable:1") and c9 ~= 0 and e9:find("2001-nnnn", 1, true) ~= nil,
    "rc=" .. tostring(c9) .. " [" .. o9 .. "]")

proc.run({ argv = { "rm", "-rf", W } })

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
