-- @trace order:1331-884p, order:1570-mxcg, order:2602-xnf7
-- @env PATH HOME
--
-- test-fragment-status-loss-row-boundary.lua — the ROW BOUNDARY of the
-- status-loss gate's `packets:` pass. Port of
-- scripts/test-fragment-status-loss-row-boundary.sh (shell-to-lua debt); the
-- same eight arms.
--
-- ORDER 1331-884p pinned the boundary in the awk of the old
-- scripts/check-fragment-status-loss.sh; ORDER 1570-mxcg ported the gate to
-- scripts/lua/check-fragment-status-loss.lua, which reads every fragment with
-- yaml.parse. This fixture proves the port reads what each awk generation got
-- wrong. The awk passes are taken VERBATIM from git history, never re-written:
--   PRE  (11e65bc86)  a nested list between packet_id and status dropped the
--                     pair, and a FLAT row (marker at indent 0) was never read
--   LAST (537b09f6e)  the status capture matched `status:` at any depth, so a
--                     block scalar QUOTING `status: completed` was read as the
--                     packet's status
--
--   0  SELF-CHECK  both pinned passes extract non-empty and the runner has
--                  `script`; otherwise could-not-run, never a verdict
--   1a NESTED      an indentless nested list: PRE loses it, the port reads it
--   1b NOT YAML    1331-884p's own fixture shape is refused as UNPARSEABLE
--   2  FLAT        PRE never sees the packet; the port reads it
--   3  PROSE       LAST reads the quoted `completed`; the port reads `ready`
--   4  CORPUS      over the live ledger the port loses no pair PRE read, and
--                  reads the five rows PRE could not, BY NAME
--   5a END TO END  a nested-list `completed` for a packet folding `ready` REFUSES
--   5b END TO END  the prose fragment PASSES (no false refusal)
--
-- GRAMMAR ok:fragment-status-loss-row-boundary:<n> arms | violation:...:<n>-failed | could-not-run | skip

local fixture = require "common.fixture"
local T = fixture.new("fragment-status-loss-row-boundary")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
local OLD_SUBJECT = "scripts/check-fragment-status-loss.sh"
local GUARD = ROOT .. "/scripts/lua/check-fragment-status-loss.lua"
local PRE_SHA = "11e65bc86adfbcf35c21278278d4e37ff785b7cf"
local LAST_SHA = "537b09f6e4f4140bc1677eb6e65446ba3092c2a2"
local d = T:scratch()

local function lines(s) local t = {} for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then t[#t + 1] = l end end return t end

-- The awk program between `declared="$(awk '` and `' "$FRAG_DIR"` of a pinned .sh.
local function extract(sha)
    local r = T:run{ "git", "show", sha .. ":" .. OLD_SUBJECT, timeout_ms = 30000 }
    if r.code ~= 0 then T:skip("pin-unreachable:" .. sha .. " (shallow clone or unfetched history)") end
    local body, on = {}, false
    for _, l in ipairs(lines(r.stdout)) do
        if on and l:find([[^' "%$FRAG_DIR"]]) then break end
        if on then body[#body + 1] = l end
        if l:find([[^declared="%$%(awk]]) then on = true end
    end
    return table.concat(body, "\n")
end
local pre_src, last_src = extract(PRE_SHA), extract(LAST_SHA)
fs.write(d.rel .. "/pre.awk", pre_src .. "\n")
fs.write(d.rel .. "/last.awk", last_src .. "\n")

-- 0
local caps = T:run{ PLAN, "capabilities" }.stdout or ""
if pre_src == "" or last_src == "" or not ("\n" .. caps .. "\n"):find("\nscript\n", 1, true) then
    verdict.could_not_run("fragment-status-loss-row-boundary",
        "a pinned awk pass could not be extracted, or the plan binary cannot run Lua — not a verdict on the gate")
end
out.line("note: arm 0 can measure: pre=" .. #lines(pre_src) .. " last=" .. #lines(last_src) .. " awk lines")

local function awk_pairs(prog, file) return text.trim(T:run{ "awk", "-f", d.abs .. "/" .. prog, file }.stdout or "") end
local function frag(name, ...) fs.write(d.rel .. "/" .. name, table.concat({ ... }, "\n") .. "\n"); return d.abs .. "/" .. name end
-- A scratch repo holding ONE fragment; the port's --dump-declared reads it.
local function lua_pairs(name, file)
    local r = d.rel .. "/" .. name
    fs.mkdir(r .. "/plan/index.d")
    fs.write(r .. "/plan/index.yaml", "plan_index:\n  version: v1\n  root: plan/\n  steps: []\n")
    fs.write(r .. "/plan/index.d/a.yaml", fs.read(file:sub(#ROOT + 2)))
    local o = T:run{ PLAN, "script", "run", GUARD, "--", "--dump-declared", cwd = d.abs .. "/" .. name,
        env_unset = { "TILLANDSIAS_REPO_ROOT" }, timeout_ms = 60000 }
    local rows = {}
    for _, l in ipairs(lines(o.stdout)) do
        if not l:find("^ok:") then
            local _, pid, st = l:match("^([^\t]*)\t([^\t]*)\t([^\t]*)")
            if pid then rows[#rows + 1] = pid .. "\t" .. st end
        end
    end
    return table.concat(rows, "\n")
end

-- 1a nested list between packet_id and status (valid YAML)
local nested = frag("nested.yaml", "packets:", "- packet_id: fixture-nested-list-between-packet-id-and-status",
    "  capability_tags:", "  - plan", "  - tooling", "  status: ready")
local pre1, post1 = awk_pairs("pre.awk", nested), lua_pairs("nested", nested)
T:arm("1a PRE awk loses the nested-list pair, the port reads it",
    pre1 == "" and post1:find("fixture-nested-list-between-packet-id-and-status\tready", 1, true) ~= nil,
    "pre=[" .. pre1 .. "] port=[" .. post1 .. "]")

-- 2 flat row, marker at indent 0
local flat = frag("flat.yaml", "packets:", "- packet_id: fixture-flat-row-marker-at-indent-zero", "  order: 9999-flat",
    "  capability_tags:", "  - macos", "  status: ready")
local pre2, post2 = awk_pairs("pre.awk", flat), lua_pairs("flat", flat)
T:arm("2 PRE awk never sees the flat packet, the port reads it",
    pre2 == "" and post2:find("fixture-flat-row-marker-at-indent-zero\tready", 1, true) ~= nil,
    "pre=[" .. pre2 .. "] port=[" .. post2 .. "]")

-- 3 a block scalar quoting a status line
local prose = frag("prose.yaml", "packets:", "  - packet_id: fixture-prose-quotes-a-status-line", "    order: 9999-prose",
    "    context: |", "      the old fragment read", "      status: completed", "      which was prose, not a field", "    status: ready")
local last3, post3 = awk_pairs("last.awk", prose), lua_pairs("prose", prose)
T:arm("3 LAST awk reads the quoted completed, the port reads exactly ready",
    last3:find("fixture-prose-quotes-a-status-line", 1, true) ~= nil and last3:find("completed", 1, true) ~= nil
        and post3 == "fixture-prose-quotes-a-status-line\tready",
    "last=[" .. last3 .. "] port=[" .. post3 .. "]")

-- 4 the live corpus
local FIVE = { "1313-w78k", "1314-2mdv", "1315-d4qd", "1323-pc8k", "1327-r4zb" }
local ls = T:run{ "find", "plan/index.d", "-maxdepth", "1", "-name", "*.yaml" }
local corpus = lines(ls.stdout)
table.sort(corpus)
if #corpus == 0 then
    verdict.could_not_run("fragment-status-loss-row-boundary", "arm 4: no fragments under plan/index.d")
end
local pre_set = {}
for _, f in ipairs(corpus) do
    for _, p in ipairs(lines(T:run{ "awk", "-f", d.abs .. "/pre.awk", f }.stdout)) do pre_set[f .. "\t" .. p] = true end
end
local port = T:run{ PLAN, "script", "run", GUARD, "--", "--dump-declared", env_unset = { "TILLANDSIAS_REPO_ROOT" }, timeout_ms = 300000 }
local port_set = {}
for _, l in ipairs(lines(port.stdout)) do if not l:find("^ok:") then port_set[l] = true end end
local lost, gained = 0, {}
for k in pairs(pre_set) do if not port_set[k] then lost = lost + 1 end end
for k in pairs(port_set) do if not pre_set[k] then gained[#gained + 1] = k end end
local g = table.concat(gained, "\n")
local missing = {}
for _, o in ipairs(FIVE) do if not g:find(o, 1, true) then missing[#missing + 1] = o end end
T:arm("4 corpus: no pair PRE read is lost, and the five rows PRE could not read are read",
    lost == 0 and #missing == 0, "lost=" .. lost .. " gained=" .. #gained .. " missing:" .. table.concat(missing, " "))

-- 5 end to end through the gate's verdict over a synthetic fold
local function e2e(name, body)
    local r = d.rel .. "/e2e-" .. name
    fs.mkdir(r .. "/plan/index.d")
    fs.write(r .. "/plan/index.yaml", table.concat({ "plan_index:", "  version: v1", "  root: plan/", "  steps:",
        "    - packet_id: fixture-nested-list-between-packet-id-and-status",
        "      order: 9001", '      title: "nested"', "      status: ready", "      kind: fix", "      depends_on: []",
        "    - packet_id: fixture-prose-quotes-a-status-line",
        "      order: 9002", '      title: "prose"', "      status: ready", "      kind: fix", "      depends_on: []" }, "\n") .. "\n")
    fs.write(r .. "/plan/index.d/a.yaml", body)
    local o = T:run{ PLAN, "script", "run", GUARD, "--", "--plan", PLAN, cwd = d.abs .. "/e2e-" .. name,
        env_unset = { "TILLANDSIAS_REPO_ROOT", "TILLANDSIAS_PLAN_BIN" }, timeout_ms = 60000 }
    return (o.stdout or "") .. (o.stderr or ""), o.code
end
local nested_body = fs.read(d.rel .. "/nested.yaml")
local o5, rc5 = e2e("nested", (nested_body:gsub("\n  status: ready\n", "\n  status: completed\n")))
T:arm("5a a seeded discarded closure REFUSES", rc5 == 1
    and o5:find("fixture-nested-list-between-packet-id-and-status: declared 'completed' in a fragment, folds as 'ready'", 1, true) ~= nil,
    "rc=" .. tostring(rc5) .. " " .. o5:gsub("\n", " "):sub(1, 300))
local o1b, rc1b = e2e("invalid", table.concat({ "packets:", "  - packet_id: fixture-nested-list-between-packet-id-and-status",
    "    capability_tags:", "  - plan", "  - tooling", "    status: ready" }, "\n") .. "\n")
T:arm("1b the 1331-884p shape is not YAML and is refused as UNPARSEABLE", rc1b == 1 and o1b:find("UNPARSEABLE", 1, true) ~= nil,
    "rc=" .. tostring(rc1b) .. " " .. o1b:gsub("\n", " "):sub(1, 300))
local o5b, rc5b = e2e("prose", fs.read(d.rel .. "/prose.yaml"))
T:arm("5b prose quoting status: completed passes", rc5b == 0 and ("\n" .. o5b):find("\nok:no%-fragment%-status%-loss:") ~= nil,
    "rc=" .. tostring(rc5b) .. " " .. o5b:gsub("\n", " "):sub(1, 300))
T:finish()
