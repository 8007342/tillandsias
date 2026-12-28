#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN STATUS_LOSS_PIN_SHA STATUS_LOSS_LAST_SHA
-- @trace order:1331-884p, order:1570-mxcg
--
-- test-fragment-status-loss-row-boundary.lua — the ROW BOUNDARY of the status-
-- loss gate's `packets:` pass. Lua port of the .sh fixture. ORDER 1331-884p
-- pinned the boundary in the awk of scripts/check-fragment-status-loss.sh;
-- ORDER 1570-mxcg ported the gate to scripts/lua/check-fragment-status-loss.lua,
-- which reads every fragment with yaml.parse, so this fixture proves the port
-- reads what each awk generation got wrong.
--
-- The awk passes are taken VERBATIM from git history, never re-implemented:
--   PRE_SHA  (11e65bc86)  before 1331-884p: a nested list between packet_id and
--            status dropped the pair, and a FLAT row (marker at indent 0) was
--            never read at all.
--   LAST_SHA (537b09f6e)  the .sh's final version: a block scalar QUOTING
--            `status: completed` is read as the packet's status (yoga
--            2026-10-10: it reads `completed` for a packet declared `ready`).
--
-- ARMS. Each exists because a weaker version could not fail:
--   0 SELF-CHECK  both pinned passes extract non-empty and the runner has
--                 `script`; otherwise could-not-run, never a verdict.
--   1 NESTED      a: an indentless nested list (valid YAML): PRE loses the
--                 pair, the port reads it. b: 1331-884p's own fixture shape is
--                 not YAML: the port refuses it as UNPARSEABLE.
--   2 FLAT        PRE never sees the packet; the port reads it.
--   3 PROSE       LAST reads the quoted `completed`; the port reads `ready`.
--   4 CORPUS      over the live ledger the port loses no pair PRE read, and
--                 reads the five rows PRE could not, BY NAME.
--   5 END TO END  through the gate's own verdict over a synthetic fold: a
--                 nested-list `completed` for a packet folding `ready` REFUSES,
--                 and the prose fragment PASSES.
--
-- Usage: tillandsias-plan script run scripts/lua/test-fragment-status-loss-row-boundary.lua
-- Verdict: ok:fragment-status-loss-row-boundary:8/8 arms | violation:fragment-status-loss-row-boundary

local NAME = "status-loss-boundary"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local OLD_SUBJECT = "scripts/check-fragment-status-loss.sh"
local GUARD = ROOT .. "/scripts/lua/check-fragment-status-loss.lua"
local PRE_SHA = env.get("STATUS_LOSS_PIN_SHA") or "11e65bc86adfbcf35c21278278d4e37ff785b7cf"
local LAST_SHA = env.get("STATUS_LOSS_LAST_SHA") or "537b09f6e4f4140bc1677eb6e65446ba3092c2a2"

local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if not PLAN or PLAN == "" then verdict.emit("skip:" .. NAME .. ":no-plan-binary", 0) end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. (PLAN:gsub("^%./", "")) end
local SH = fixture.posix_shell()
if not SH or SH == "" then verdict.could_not_run(NAME, "no POSIX shell") end

local rc = 0
local function note(s) out.line(s) end
local function fail(s) out.line("FAIL:" .. s); rc = 1 end
local function run(argv, opts)
    opts = opts or {}; opts.argv = argv; opts.timeout_ms = opts.timeout_ms or 300000
    return proc.run(opts)
end

local REL = "target/plan-scratch/status-loss-boundary-" .. tostring(time.now_ms())
local T = ROOT .. "/" .. REL
fs.mkdir(REL)
local function finish(line, code)
    run({ "rm", "-rf", T })
    verdict.emit(line, code)
end

for _, s in ipairs({ PRE_SHA, LAST_SHA }) do
    if run({ "git", "cat-file", "-e", s .. ":" .. OLD_SUBJECT }).code ~= 0 then
        finish("skip:" .. NAME .. ":pin-unreachable:" .. s .. " (shallow clone or unfetched history)", 0)
    end
end
-- The pass between `declared="$(awk` and the closing `' "$FRAG_DIR"`, verbatim.
local function extract_pass(sha)
    local src = run({ "git", "show", sha .. ":" .. OLD_SUBJECT }).stdout or ""
    local body, on = {}, false
    for l in (src .. "\n"):gmatch("([^\n]*)\n") do
        if not on then
            if l:match('^declared="%$%(awk') then on = true end
        elseif l:match("^' \"%$FRAG_DIR\"") then break
        else body[#body + 1] = l end
    end
    return #body, table.concat(body, "\n") .. (#body > 0 and "\n" or "")
end
local npre, pre_awk = extract_pass(PRE_SHA)
local nlast, last_awk = extract_pass(LAST_SHA)
fs.write(REL .. "/pre.awk", pre_awk)
fs.write(REL .. "/last.awk", last_awk)

-- ARM 0 — CAN THIS RUN MEASURE?
local caps = run({ PLAN, "capabilities" }).stdout or ""
local has_script = ("\n" .. caps):find("\nscript\n", 1, true) ~= nil
if npre == 0 or nlast == 0 or not has_script then
    out.line("  A pinned awk pass could not be extracted, or the plan binary cannot run Lua. Nothing below measured anything; this is not a verdict on the gate.")
    finish("could-not-run:" .. NAME .. ":cannot-measure pre=" .. npre .. " last=" .. nlast .. " lines; script-runner="
        .. (has_script and 1 or 0), 2)
end
note("ok:" .. NAME .. ":arm0-can-measure:pre=" .. npre .. " last=" .. nlast .. " lines")

local function awk_pairs(awkf, frag)
    return text.trim(run({ "awk", "-f", T .. "/" .. awkf, frag }).stdout or "")
end
-- A scratch repo holding ONE fragment; the port's --dump-declared reads it.
local function repo(name, frag_rel)
    local d = REL .. "/" .. name
    fs.mkdir(d .. "/plan/index.d")
    fs.write(d .. "/plan/index.yaml", "plan_index:\n  version: v1\n  root: plan/\n  steps: []\n")
    fs.write(d .. "/plan/index.d/a.yaml", fs.read(frag_rel))
    return ROOT .. "/" .. d
end
local function lua_pairs(dir) -- "pid<TAB>status" rows the port read
    local r = run({ "/usr/bin/env", "-u", "TILLANDSIAS_REPO_ROOT", PLAN, "script", "run", GUARD, "--", "--dump-declared" },
        { cwd = dir })
    local rows = {}
    for l in (r.stdout or ""):gmatch("[^\n]+") do
        if not l:match("^ok:") then
            local f = {}
            for c in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = c end
            rows[#rows + 1] = (f[2] or "") .. "\t" .. (f[3] or "")
        end
    end
    return table.concat(rows, "\n")
end
local function frag(name, lines_) fs.write(REL .. "/" .. name, table.concat(lines_, "\n") .. "\n"); return REL .. "/" .. name end

-- ARM 1a — an INDENTLESS nested sequence (valid YAML) between packet_id and status.
local nested = frag("nested.yaml", { "packets:",
    "- packet_id: fixture-nested-list-between-packet-id-and-status",
    "  capability_tags:", "  - plan", "  - tooling", "  status: ready" })
local pre1 = awk_pairs("pre.awk", T .. "/nested.yaml")
local post1 = lua_pairs(repo("nested", nested))
if pre1 ~= "" then fail(NAME .. ":arm1a:the PRE pass should LOSE this pair (got [" .. pre1 .. "]) — the pin is not the pre-fix code") end
if post1:match("fixture%-nested%-list%-between%-packet%-id%-and%-status.*ready") then
    note("ok:" .. NAME .. ":arm1a-nested-list:pair lost by the PRE awk, read by the port")
else fail(NAME .. ":arm1a:the port did not read the nested-list pair (got [" .. post1 .. "])") end
-- 1b: 1331-884p's own fixture shape is NOT YAML; refused at arm 5 below.
local invalid = frag("nested-invalid.yaml", { "packets:",
    "  - packet_id: fixture-nested-list-between-packet-id-and-status",
    "    capability_tags:", "  - plan", "  - tooling", "    status: ready" })

-- ARM 2 — a FLAT fragment, row marker at indent 0.
local flat = frag("flat.yaml", { "packets:",
    "- packet_id: fixture-flat-row-marker-at-indent-zero", "  order: 9999-flat",
    "  capability_tags:", "  - macos", "  status: ready" })
local pre2 = awk_pairs("pre.awk", T .. "/flat.yaml")
local post2 = lua_pairs(repo("flat", flat))
if pre2 ~= "" then fail(NAME .. ":arm2:the PRE pass should not SEE this packet at all (got [" .. pre2 .. "])") end
if post2:match("fixture%-flat%-row%-marker%-at%-indent%-zero.*ready") then
    note("ok:" .. NAME .. ":arm2-flat-row:packet invisible to the PRE awk, read by the port")
else fail(NAME .. ":arm2:the port did not read the flat packet (got [" .. post2 .. "])") end

-- ARM 3 — a block scalar QUOTING a status line.
local prose = frag("prose.yaml", { "packets:",
    "  - packet_id: fixture-prose-quotes-a-status-line", "    order: 9999-prose",
    "    context: |", "      the old fragment read", "      status: completed",
    "      which was prose, not a field", "    status: ready" })
local last3 = awk_pairs("last.awk", T .. "/prose.yaml")
local post3 = lua_pairs(repo("prose", prose))
if not last3:match("fixture%-prose%-quotes%-a%-status%-line.*completed") then
    fail(NAME .. ":arm3:the LAST awk should read the QUOTED status (got [" .. last3 .. "]) — the pin is not the defective code")
end
if post3 == "fixture-prose-quotes-a-status-line\tready" then
    note("ok:" .. NAME .. ":arm3-prose:the LAST awk read the quoted 'completed', the port reads the field 'ready'")
else fail(NAME .. ":arm3:the port did not read exactly the declared status (got [" .. post3 .. "])") end

-- ARM 4 — THE LIVE CORPUS: NOTHING LOST, THE FIVE READ BY NAME. The PRE awk
-- runs once PER FRAGMENT (its state is per file), driven by a scratch loop.
local FIVE = { "1313-w78k", "1314-2mdv", "1315-d4qd", "1323-pc8k", "1327-r4zb" }
fs.write(REL .. "/corpus.sh", 'for f in plan/index.d/*.yaml; do [ -f "$f" ] || continue; '
    .. 'awk -f "$1" "$f" 2>/dev/null | awk -v f="$f" \'{ print f "\\t" $0 }\'; done\n')
local cr = run({ SH, T .. "/corpus.sh", T .. "/pre.awk" }, { cwd = ROOT })
local pre_set, npre_rows = {}, 0
for l in (cr.stdout or ""):gmatch("[^\n]+") do if not pre_set[l] then pre_set[l] = true; npre_rows = npre_rows + 1 end end
local cantrun = 0
local okl, listing = pcall(fs.list, "plan/index.d")
local nfrag = 0
if okl and listing then for _, e in ipairs(listing) do if tostring(e):match("%.yaml$") then nfrag = nfrag + 1 end end end
if nfrag == 0 then
    cantrun = 1
    note("could-not-run:" .. NAME .. ":arm4:no fragments found under plan/index.d — not a verdict on the gate")
else
    local pr = run({ "/usr/bin/env", "-u", "TILLANDSIAS_REPO_ROOT", PLAN, "script", "run", GUARD, "--", "--dump-declared" }, { cwd = ROOT })
    local port_set = {}
    for l in (pr.stdout or ""):gmatch("[^\n]+") do if not l:match("^ok:") then port_set[l] = true end end
    local lost, gained, gained_text = 0, 0, {}
    for k in pairs(pre_set) do if not port_set[k] then lost = lost + 1 end end
    for k in pairs(port_set) do if not pre_set[k] then gained = gained + 1; gained_text[#gained_text + 1] = k end end
    local g = table.concat(gained_text, "\n")
    if lost ~= 0 then fail(NAME .. ":arm4:pairs the PRE awk read are LOST by the port: " .. lost) end
    local missing = {}
    for _, o in ipairs(FIVE) do if not g:find(o, 1, true) then missing[#missing + 1] = o end end
    if #missing > 0 then
        fail(NAME .. ":arm4:these rows were NOT read by the port: " .. table.concat(missing, " ") .. " (gained=" .. gained .. ", lost=" .. lost .. ")")
    else
        note("ok:" .. NAME .. ":arm4-corpus:" .. gained .. " pair(s) gained over PRE, 0 lost — all five named rows read: " .. table.concat(FIVE, " "))
    end
end

-- ARM 5 — END TO END, THROUGH THE GATE'S VERDICT over a synthetic fold.
local function e2e(name, frag_rel)
    local d = REL .. "/e2e-" .. name
    fs.mkdir(d .. "/plan/index.d")
    fs.write(d .. "/plan/index.yaml", table.concat({ "plan_index:", "  version: v1", "  root: plan/", "  steps:",
        "    - packet_id: fixture-nested-list-between-packet-id-and-status",
        "      order: 9001", '      title: "nested"', "      status: ready", "      kind: fix", "      depends_on: []",
        "    - packet_id: fixture-prose-quotes-a-status-line",
        "      order: 9002", '      title: "prose"', "      status: ready", "      kind: fix", "      depends_on: []" }, "\n") .. "\n")
    fs.write(d .. "/plan/index.d/a.yaml", fs.read(frag_rel))
    local r = run({ "/usr/bin/env", "-u", "TILLANDSIAS_REPO_ROOT", "-u", "TILLANDSIAS_PLAN_BIN", PLAN, "script", "run", GUARD,
        "--", "--plan", PLAN }, { cwd = ROOT .. "/" .. d })
    return (r.stdout or "") .. (r.stderr or ""), r.code
end
local function oneline(s) return (s:gsub("\n", " ")) end
local nc = fs.read(nested):gsub("\n  status: ready\n", "\n  status: completed\n")
local nested_completed = frag("nested-completed.yaml", { (nc:gsub("\n$", "")) })
local o, c = e2e("nested", nested_completed)
if c == 1 and o:find("fixture-nested-list-between-packet-id-and-status: declared 'completed' in a fragment, folds as 'ready'", 1, true) then
    note("ok:" .. NAME .. ":arm5a-seeded-violation:the nested-list terminal declaration the fold discarded REFUSES")
else fail(NAME .. ":arm5a:a seeded discarded closure did not refuse (rc=" .. tostring(c) .. "): " .. oneline(o)) end
o, c = e2e("invalid", invalid)
if c == 1 and o:find("UNPARSEABLE", 1, true) then
    note("ok:" .. NAME .. ":arm1b-not-yaml:the 1331-884p fixture shape is refused as UNPARSEABLE, never read as nothing")
else fail(NAME .. ":arm1b:a fragment that is not YAML was not refused as unparseable (rc=" .. tostring(c) .. "): " .. oneline(o)) end
o, c = e2e("prose", prose)
if c == 0 and ("\n" .. o):find("\nok:no%-fragment%-status%-loss:") then
    note("ok:" .. NAME .. ":arm5b-no-false-refusal:prose quoting 'status: completed' passes")
else fail(NAME .. ":arm5b:the prose fragment was refused (rc=" .. tostring(c) .. "): " .. oneline(o)) end

if rc == 0 and cantrun > 0 then finish("could-not-run:fragment-status-loss-row-boundary:arm4-no-corpus", 2) end
if rc == 0 then finish("ok:fragment-status-loss-row-boundary:8/8 arms", 0) end
finish("violation:fragment-status-loss-row-boundary", 1)
