#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:methodology-accountability, order:690-2kwd, order:943-3xyf, order:2897-2rvb
--
-- test-delegate-outcome.lua — scripts/lua/delegate-outcome.lua over scratch
-- checkouts, registries and ledgers, with stubbed pgrep, ps and plan binary.
-- The real pgrep is exercised by litmus:delegate-outcome-disposition-not-silent-shape.
--
--   1 register and its record      2 usage refusals       3 the three dispositions
--   4 which token counts           5 the default probe    6 a probe that cannot run
--   7 sweep                        8 a death that cannot be filed
--   9 local-record append
--
-- Usage: tillandsias-plan script run scripts/lua/test-delegate-outcome.lua
-- Verdict: ok:delegate-outcome-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("delegate-outcome-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.shim_plan_binary()
if not PLAN then T:skip("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end

local D = T:git_repo("checkout")
local STATE, BIN = D.abs .. "/state", D.abs .. "/bin"
fs.mkdir(D.rel .. "/plan/index.d")
fs.mkdir(D.rel .. "/led")
fs.mkdir(D.rel .. "/bin")
local function stub(name, body)
    fs.write(D.rel .. "/bin/" .. name, "#!/usr/bin/env bash\n" .. body .. "\n")
    T:must{ "chmod", "+x", BIN .. "/" .. name }
end
-- The plan stub answers next-order and append-event, and hands `script run` to the real one.
local LOG = D.abs .. "/append.log"
local function plan_stub(next_order, append_rc)
    stub("plan", 'case "$1" in\nnext-order) ' .. next_order .. ' ;;\nappend-event) printf "%s\\n" "$@" > "' .. LOG
        .. '"; while [ $# -gt 0 ]; do [ "$1" != --summary-file ] || cat -- "$2" >> "' .. LOG .. '"; shift; done; echo appended; exit '
        .. (append_rc or 0) .. ' ;;\n*) exec "' .. PLAN .. '" "$@" ;;\nesac')
end
plan_stub("echo 9001-abcd; echo noise >&2")

local function tool(args, over)
    local argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/delegate-outcome.lua", "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local e = { PATH = BIN .. ":" .. env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_DELEGATE_STATE = STATE,
        TILLANDSIAS_PLAN_BIN = BIN .. "/plan" }
    for k, v in pairs(over or {}) do e[k] = v end
    local r = T:run{ cwd = D.abs, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000, table.unpack(argv) }
    return { rc = r.code, out = r.stdout or "", all = "rc=" .. tostring(r.code) .. " " .. (r.stdout or "") .. (r.stderr or "") }
end
local function has(r, line) return text.contains("\n" .. r.out, "\n" .. line .. "\n") end
local function rec(id) local p = D.rel .. "/state/" .. id .. ".rec"; return fs.exists(p) and fs.read(p) or "" end
local function register(id, alive, glob, order)
    local a = { "register", "--id", id, "--order", order or "o-1" }
    if alive then a[#a + 1] = "--alive-cmd"; a[#a + 1] = alive end
    if glob then a[#a + 1] = "--ledger-glob"; a[#a + 1] = glob end
    return tool(a)
end
local function is(name, id, line, rc)
    local r = tool{ "reconcile", "--id", id }
    T:arm(name, r.rc == (rc or 0) and has(r, line), r.all)
end

-- 1
local r = register("R1", nil, nil, "77-abcd")
T:arm("1a register says so", r.rc == 0 and has(r, "registered:R1 77-abcd"), r.all)
T:arm("1b the record holds every field and the default probe and ledger",
    rec("R1"):gsub("launched_at=%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n", "launched_at=T\n")
    == "id=R1\norder=77-abcd\nlaunched_at=T\nalive_cmd=:default:\nledger_glob=plan/index.yaml plan/index.d/*.yaml\nfiled=no\n", rec("R1"))
r = tool({ "register", "--id", "R2", "--order", "o-1" }, { TILLANDSIAS_DELEGATE_LEDGER_GLOB = "elsewhere/*" })
T:arm("1c the caller's default ledger glob is recorded", r.rc == 0 and text.contains(rec("R2"), "\nledger_glob=elsewhere/*\n"), rec("R2"))
r = tool({ "register", "--id", "R3", "--order", "o-1" }, { TILLANDSIAS_DELEGATE_STATE = "", XDG_STATE_HOME = D.abs .. "/xdg" })
T:arm("1d the registry defaults to the XDG state directory", r.rc == 0
    and fs.exists(D.rel .. "/xdg/tillandsias/delegate-runs/R3.rec"), r.all)
r = tool{ "token", "R1", "done" }
T:arm("1e token prints the token a delegate must write", r.rc == 0 and has(r, "delegate-outcome:R1:done"), r.all)
T:must{ "rm", "-rf", STATE }

-- 2
local function usage(name, args)
    local u = tool(args)
    T:arm("2 " .. name, u.rc == 2 and text.contains(u.out, "refused:delegate-outcome:"), u.all)
end
usage("no command", {})
usage("an unknown command", { "nope" })
usage("register without --id", { "register", "--order", "o" })
usage("register without --order", { "register", "--id", "x" })
usage("an unknown option", { "register", "--id", "x", "--order", "o", "--nope", "1" })
usage("an option without its value", { "register", "--order", "o", "--id" })
usage("an id that leaves the registry", { "register", "--id", "../x", "--order", "o" })
usage("a two-line order", { "register", "--id", "x", "--order", "o\nfiled=yes" })
usage("token with one argument", { "token", "x" })
usage("sweep with an argument", { "sweep", "now" })
usage("reconcile of an unregistered id", { "reconcile", "--id", "ghost" })
T:arm("2 a refused register wrote no record", not fs.exists(D.rel .. "/state/x.rec") and not fs.exists(D.rel .. "/x.rec"), "a record exists")

-- 3
fs.write(D.rel .. "/led/a.yaml", "none\n")
local LED = D.abs .. "/led/*.yaml"
register("N", "false", LED)
is("3a no token and not alive is a death", "N", "outcome:died-without-outcome N o-1")
register("L", "test -d led", LED)
is("3b no token and a passing probe is running", "L", "outcome:still-running L o-1")
register("F", "true", LED)
fs.write(D.rel .. "/led/b.yaml", 'summary: "x delegate-outcome:F:done y"\nsummary: "delegate-outcome:F:blocked"\n')
is("3c a token is evidence even while the probe passes, and the first one counts", "F", "outcome:finished-with-evidence F o-1 done")

-- 4
fs.write(D.rel .. "/led/c.yaml", "delegate-outcome:p1:done delegate-outcome:qXr:done\n")
register("p", "false", LED)
is("4a a longer id's token is not this one's", "p", "outcome:died-without-outcome p o-1")
register("q.r", "false", LED)
is("4b a dot in an id is literal", "q.r", "outcome:died-without-outcome q.r o-1")
fs.write(D.rel .. "/led/d.txt", "delegate-outcome:two:progress\n")
register("two", "false", "missing/*.yaml " .. D.abs .. "/led/*.txt")
is("4c every pattern is searched and an unmatched one is skipped", "two", "outcome:finished-with-evidence two o-1 progress")
register("rel", "false", "led/*.yml")
fs.write(D.rel .. "/led/e.yml", "delegate-outcome:rel:done\n")
is("4d a relative pattern is read from the checkout", "rel", "outcome:finished-with-evidence rel o-1 done")
fs.write(D.rel .. "/state/old.rec", "id=old\norder=o-1\nalive_cmd=false\nledger_glob=\nfiled=no\n")
is("4e an empty glob in a record means no token", "old", "outcome:died-without-outcome old o-1")

register("none", "false", "missing/*.yaml")
is("4h a ledger with no files yet means no token", "none", "outcome:died-without-outcome none o-1")
stub("grep", "echo unreadable >&2; exit 2")
register("g", "false", LED)
is("4f a ledger that cannot be read is not a death", "g", "could-not-run:delegate-outcome:ledger-read", 3)
stub("grep", "echo delegate-outcome:g:done; echo unreadable >&2; exit 2")
is("4g but a token found beside an unreadable file counts", "g", "outcome:finished-with-evidence g o-1 done")
T:must{ "rm", "-f", BIN .. "/grep" }

-- 5. pgrep answers from a file of pids, ps from one file per pid.
local function procs(list, rc)
    local pids = {}
    for pid, args in pairs(list) do pids[#pids + 1] = pid; fs.write(D.rel .. "/bin/args." .. pid, args .. "\n") end
    table.sort(pids)
    stub("pgrep", (#pids > 0 and "printf '%s\\n' " .. table.concat(pids, " ") .. "; " or "") .. "exit " .. (rc or (#pids > 0 and 0 or 1)))
    stub("ps", 'for p; do :; done\ncat "' .. BIN .. '/args.$p" 2>/dev/null || exit 1')
end
register("d1", nil, LED)
procs{}
is("5a no process is a death", "d1", "outcome:died-without-outcome d1 o-1")
procs{ ["101"] = "tillandsias-plan script run scripts/lua/delegate-outcome.lua -- reconcile --id d1", ["102"] = "bash -c delegate-outcome d1" }
is("5b this tool's own processes are not the delegate", "d1", "outcome:died-without-outcome d1 o-1")
procs{ ["101"] = "bash -c delegate-outcome d1", ["103"] = "tillandsias forge --opencode --prompt d1" }
is("5c any other process with the id is", "d1", "outcome:still-running d1 o-1")
procs{ ["104"] = "" }
is("5d a process that exited before ps saw it is not", "d1", "outcome:died-without-outcome d1 o-1")
fs.write(D.rel .. "/state/leg.rec", "id=leg\norder=o-1\nalive_cmd=pgrep -f leg\nledger_glob=" .. LED .. "\nfiled=no\n")
procs{ ["101"] = "sh -c pgrep -f leg delegate-outcome" }
is("5e a record from before 943-3xyf gets the fixed probe", "leg", "outcome:died-without-outcome leg o-1")

-- 6
T:must{ "rm", "-rf", STATE }
register("u", nil, LED)
procs({}, 2)
r = tool{ "reconcile", "--id", "u" }
T:arm("6a a pgrep that fails is not a death", r.rc == 3 and has(r, "could-not-run:delegate-outcome:process-probe")
    and not text.contains(r.out, "outcome:died"), r.all)
r = tool{ "sweep" }
T:arm("6b and the sweep files nothing", r.rc == 3 and #fs.list(D.rel .. "/plan/index.d") == 0, r.all)
register("k", "kill -9 $$", LED)
is("6c an --alive-cmd whose shell was killed is not a death", "k", "could-not-run:delegate-outcome:process-probe", 3)
T:must{ "rm", "-rf", STATE }

-- 7
r = tool{ "sweep" }
T:arm("7a an absent registry sweeps clean", r.rc == 0 and has(r, "sweep:no-registered-runs"), r.all)
register("dead", "false", LED, "o-9")
register("F", "false", LED)
register("L", "true", LED)
r = tool{ "sweep", "--dry-run" }
T:arm("7b a dry run names the death", r.rc == 0 and has(r, "outcome:died-without-outcome dead o-9") and has(r, "would-file:died-without-outcome dead o-9"), r.all)
T:arm("7c and changes nothing", #fs.list(D.rel .. "/plan/index.d") == 0 and text.contains(rec("dead"), "\nfiled=no\n") and rec("F") ~= "", rec("dead"))
r = tool{ "sweep" }
local filed = fs.list(D.rel .. "/plan/index.d")
local name = (filed[1] or ""):match("[^/]+$") or ""
T:arm("7d a sweep files the death once, under a UTC time stamp", r.rc == 0 and #filed == 1
    and name:find("^%d%d%d%d%d%d%d%dt%d%d%d%d%d%dz%-delegate%-silent%-death%-dead%.yaml$") ~= nil
    and has(r, "filed:died-without-outcome dead o-9 9001-abcd plan/index.d/" .. name), r.all)
local body = fs.read(D.rel .. "/plan/index.d/" .. name)
T:arm("7e the fragment names the delegate, its order and the new order", text.contains(body, "\n    order: 9001-abcd\n")
    and text.contains(body, "packet_id: delegate-silent-death-dead\n") and text.contains(body, "(assigned o-9)")
    and not body:find("@%u+@"), body)
local y = T:run{ PLAN, "validate-yaml", D.abs .. "/plan/index.d/" .. name, cwd = ROOT }
T:arm("7f and is YAML", y.code == 0, (y.stdout or "") .. (y.stderr or ""))
T:arm("7g a finished run is retired and a running one kept", rec("F") == "" and text.contains(rec("L"), "\nfiled=no\n"), rec("F") .. rec("L"))
T:arm("7h the death is marked, with the rest of its record", text.contains(rec("dead"), "id=dead\norder=o-9\n")
    and text.contains(rec("dead"), "\nfiled=yes\n"), rec("dead"))
r = tool{ "sweep" }
T:arm("7i a second sweep does not file it again", r.rc == 0 and has(r, "already-filed:dead o-9") and #fs.list(D.rel .. "/plan/index.d") == 1, r.all)

-- 8
register("late", "false", LED)
plan_stub("echo broken >&2; exit 1")
r = tool{ "sweep" }
T:arm("8a without a next order the sweep refuses with the reason", r.rc == 2 and has(r, "refused:delegate-outcome:no-next-order")
    and text.contains(r.all, "broken"), r.all)
T:arm("8b and the death is still unfiled", text.contains(rec("late"), "\nfiled=no\n") and #fs.list(D.rel .. "/plan/index.d") == 1, rec("late"))

-- 9. The scratch checkout holds the ladder, which local-record runs by its path.
fs.mkdir(D.rel .. "/scripts/lua")
fs.mkdir(D.rel .. "/target")
fs.write(D.rel .. "/scripts/lua/local-delegate-ladder.lua", fs.read("scripts/lua/local-delegate-ladder.lua"))
plan_stub("echo 9001-abcd")
local function record(...) return tool({ "local-record", "--model", "m", "--quant", "q", "--order", "o-1", "--disposition", ... }, { TILLANDSIAS_AGENT_ID = "agent-x" }) end
local TOKEN = "local-delegate:m:q:o-1:accepted:0:0"
r = record("accepted", "--dry-run")
T:arm("9a a dry run prints the token and appends nothing", r.rc == 0 and has(r, TOKEN) and not fs.exists(D.rel .. "/append.log"), r.all)
r = record("accepted", "--host", "yoga")
local log_ = fs.exists(D.rel .. "/append.log") and fs.read(D.rel .. "/append.log") or ""
T:arm("9b the event goes to the order with the token as its summary", r.rc == 0 and has(r, "appended") and has(r, TOKEN)
    and log_:find("^append%-event\no%-1\nlocal%-delegate%-outcome\n") ~= nil and text.contains(log_, "\nlocal-delegate outcome " .. TOKEN .. "\n"), r.all .. log_)
T:arm("9c with the caller's agent and host", text.contains(log_, "\n--agent\nagent-x\n--host\nyoga\n"), log_)
T:arm("9d and its summary file is removed", #fs.list(D.rel .. "/target") == 0, "target/ is not empty")
plan_stub("echo 9001-abcd", 4)
r = record("accepted")
T:arm("9e a failed append is refused and prints no token", r.rc == 1 and has(r, "refused:delegate-outcome:local-record:append-failed")
    and not has(r, TOKEN), r.all)
T:finish()
