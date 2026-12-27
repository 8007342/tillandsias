#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:methodology-accountability, order:690-2kwd, order:943-3xyf, order:1834-ujsf, order:2897-2rvb
-- @env PATH HOME XDG_STATE_HOME TILLANDSIAS_DELEGATE_STATE TILLANDSIAS_DELEGATE_LEDGER_GLOB TILLANDSIAS_AGENT_ID TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- delegate-outcome.lua — the host-readable disposition channel for in-forge
-- delegates. Ported from delegate-outcome.sh. A stage-0 delegate runs in an
-- ephemeral forge and can vanish with no trace; at cycle end the host must
-- still be able to tell finished-with-evidence from still-running from
-- died-without-outcome, and a silent death must file itself within one cycle.
--
-- Two halves:
--   1. A DURABLE HOST-OWNED REGISTRY (survives forge teardown and the per-cycle
--      tmp sweep), one <id>.rec per launch: id, order, launch time, liveness probe.
--      $TILLANDSIAS_DELEGATE_STATE, default
--      ${XDG_STATE_HOME:-$HOME/.local/state}/tillandsias/delegate-runs.
--   2. A LEDGER TOKEN the delegate writes as its exit evidence: an event on its
--      order whose summary holds `delegate-outcome:<id>:<disposition>`. It reaches
--      the host by `git fetch`, so nothing queries the delegate's forge stack.
--
-- Usage: tillandsias-plan script run scripts/lua/delegate-outcome.lua -- <command>
--   register --id ID --order ORDER [--alive-cmd CMD] [--ledger-glob GLOB]
--   reconcile --id ID
--   sweep [--dry-run]        reconcile every registered run; file silent deaths
--   token ID DISPOSITION     the exact token a delegate must emit
--   local-record --model M --quant Q --order O --disposition accepted|rejected|reverted
--                [--tokens-avoided N] [--retries N] [--harness-verdict LINE]
--                [--agent A] [--host H] [--dry-run]
--
-- Output: the same lines the .sh printed, then one verdict line.
--   reconcile  outcome:finished-with-evidence <id> <order> <token-disposition>
--              outcome:still-running          <id> <order>
--              outcome:died-without-outcome   <id> <order>
--   sweep      those lines, then already-filed:, would-file: or filed: per death,
--              or sweep:no-registered-runs
--   verdict    ok:delegate-outcome:<what>                    0
--              refused:delegate-outcome:<reason>             2  usage, or nothing to act on
--              refused:delegate-outcome:local-record:<why>   1  bad token or failed append
--              could-not-run:delegate-outcome:<reason>       3  no process probe or no write
--
-- A custom --alive-cmd runs under bash with the script runner's environment: an
-- allowlist, not the caller's whole environment.

local fixture = require "common.fixture"
local argv_batch = require "common.argv_batch"
local shell = require "common.shell"

local ROOT = fixture.repo_root()
local function setting(name, default)
    local v = env.get(name) or ""
    return v ~= "" and v or default
end
local STATE = setting("TILLANDSIAS_DELEGATE_STATE",
    setting("XDG_STATE_HOME", (env.get("HOME") or "") .. "/.local/state") .. "/tillandsias/delegate-runs")
-- The committed ledger and its append-only fragments, relative to the checkout.
local GLOB = setting("TILLANDSIAS_DELEGATE_LEDGER_GLOB", "plan/index.yaml plan/index.d/*.yaml")

local function refuse(reason, detail, code)
    log.raw("delegate-outcome: " .. detail)
    verdict.emit("refused:delegate-outcome:" .. reason, code or 2)
end
local function cannot(reason, detail)
    log.raw("delegate-outcome: " .. detail)
    verdict.emit("could-not-run:delegate-outcome:" .. reason, 3)
end
local function done(what) verdict.emit("ok:delegate-outcome:" .. what, 0) end

local function run(argv, stdin)
    local r = proc.run{ argv = argv, cwd = ROOT, stdin = stdin or "", timeout_ms = 60000 }
    return r.status == "exited" and r.code or -1, r.stdout or "", r.stderr or ""
end
-- The binary running this script unless the caller names one: a PATH copy can be older.
local function plan_binary() return fixture.shim_plan_binary() or "" end
local function now() return os.date("!%Y-%m-%dT%H:%M:%SZ") end
local function lines(s) return s:gmatch("[^\r\n]+") end

-- --name value pairs; names maps each to true (takes a value) or "flag".
local function options(cmd, args, names)
    local o, i = {}, 1
    while i <= #args do
        local name = args[i]:match("^%-%-(.+)$")
        local kind = name and names[name]
        if not kind then refuse("usage", cmd .. ": unknown arg " .. args[i]) end
        if kind == "flag" then
            o[name] = true
            i = i + 1
        else
            if args[i + 1] == nil then refuse("usage", cmd .. ": --" .. name .. " needs a value") end
            o[name] = args[i + 1]
            i = i + 2
        end
    end
    return o
end
local function need(cmd, o, name)
    if (o[name] or "") == "" then refuse("usage", cmd .. ": --" .. name .. " required") end
    return o[name]
end
-- The id is a file name, a token field and a YAML scalar, so it is one plain word.
local function check_id(cmd, id)
    if not id:find("^[%w_][%w._-]*$") then refuse("usage", cmd .. ": id must match [A-Za-z0-9_][A-Za-z0-9._-]*: " .. id) end
    return id
end

-- ------------------------------------------------------------------ registry
local function rec_path(id) return STATE .. "/" .. id .. ".rec" end
-- Through a temporary file and a rename, so a reader never sees half a record.
local function write_rec(path, body)
    local tmp = path .. ".tmp"
    if run({ "mkdir", "-p", "--", STATE }) ~= 0 or run({ "tee", "--", tmp }, body) ~= 0 or run({ "mv", "-f", "--", tmp, path }) ~= 0 then
        cannot("registry-write", "cannot write " .. path)
    end
end
local function read_rec(path)
    local code, body = run{ "cat", "--", path }
    if code ~= 0 then return nil end
    local rec = { body = body }
    for line in lines(body) do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k and rec[k] == nil then rec[k] = v end
    end
    return rec
end

-- -------------------------------------------------------------------- ledger
-- The disposition of the first token for this id in the glob's files, or nil.
-- A missing token is the died-without-outcome path, so it is never an error;
-- an empty glob, or one that matches nothing, means no token (690-2kwd).
local function find_token(id, glob)
    if text.trim(glob) == "" then return nil end
    local listing = shell.must("ledger-files", 'for f in $1; do if [ -f "$f" ]; then printf "%s\\n" "$f"; fi; done',
        { args = { glob }, cwd = ROOT })
    local files = {}
    for f in lines(listing) do files[#files + 1] = f end
    if #files == 0 then return nil end
    local key = "delegate-outcome:" .. id .. ":"
    local r = argv_batch.run({ "grep", "-hoE", "-e", key:gsub("%.", "[.]") .. "[A-Za-z0-9_-]+", "--" }, files, { cwd = ROOT })
    local hit = (r.stdout or ""):match("[^\r\n]+")
    if hit then return hit:sub(#key + 1) end
    -- grep exits 1 when it read everything and found nothing. More than that
    -- means a file it could not read, and the token may be in that one.
    if r.code == nil or r.code > 1 then cannot("ledger-read", "grep failed over the ledger: " .. (r.stderr or "")) end
    return nil
end

-- ------------------------------------------------------------------ liveness
-- The default probe (943-3xyf): is a process OTHER than this tool running with
-- this id on its command line? This tool's own processes, and a shell that was
-- asked to run it, carry the id too; they are told apart by the tool's name,
-- which a real delegate's command line (`tillandsias <project> --prompt ...`)
-- never contains.
local function default_alive(id)
    local code, pids = run{ "pgrep", "-f", "--", (id:gsub("%.", "[.]")) }
    if code == 1 then return false end
    -- No pgrep, or a pgrep that failed, says nothing about the delegate.
    if code ~= 0 then cannot("process-probe", "pgrep could not run (exit " .. code .. "); the delegate's liveness is unknown") end
    for pid in pids:gmatch("%d+") do
        local rc, args = run{ "ps", "-o", "args=", "-p", pid }
        if rc == -1 then cannot("process-probe", "ps could not run; the delegate's liveness is unknown") end
        args = text.trim(args)  -- empty: it exited between pgrep and ps
        if args ~= "" and not args:find("delegate-outcome", 1, true) then return true end
    end
    return false
end
local function is_alive(cmd, id)
    -- Records written before 943-3xyf hold the literal `pgrep -f <id>`, which
    -- matched the shell that ran it; they get the fixed probe too.
    if cmd == "" or cmd == ":default:" or cmd == "pgrep -f " .. id then return default_alive(id) end
    -- Not strict: the command is the caller's, written for a plain shell.
    local r = shell.run("alive-cmd", cmd, { cwd = ROOT, strict = false, timeout_ms = 60000 })
    -- 2371-r2v9: on Windows a shell that signal N killed reads as exited N*256. No shell exits above 255.
    if r.status ~= "exited" or r.code < 0 or r.code > 255 then cannot("process-probe", "the --alive-cmd could not be run or did not finish; the delegate's liveness is unknown") end
    return r.code == 0
end

-- One registered run's disposition, printed as its outcome line.
local function reconcile(id, rec)
    local order = rec.order or ""
    local disp = find_token(id, rec.ledger_glob or "")
    local what = disp and "finished-with-evidence"
        or is_alive(rec.alive_cmd or "", id) and "still-running" or "died-without-outcome"
    out.line("outcome:" .. what .. " " .. id .. " " .. order .. (disp and " " .. disp or ""))
    return what
end

-- A silent death, as an append-only ledger fragment.
local FRAGMENT = [[
# Ledger fragment — append-only, IMMUTABLE once written.
# Auto-filed by scripts/lua/delegate-outcome.lua sweep (order 690-2kwd).
packets:

  - packet_id: delegate-silent-death-@ID@
    order: @NEXT@
    status: ready
    desired_release: v0.6
    priority: p3
    title: "In-forge delegate @ID@ (assigned @ORDER@) died without a recorded outcome"
    kind: finding
    deliverable: root-cause why delegate @ID@ vanished with no ledger token; harden the surgical prompt or the forge lifecycle
    depends_on: []
    pickup_role: linux
    capability_tags: [delegation, forge, observability, finding]
    context: >
      Auto-filed by the delegate-outcome channel: delegate @ID@, launched
      against order @ORDER@, left NO delegate-outcome ledger token and its
      liveness probe reports it gone. Per the methodology, a delegate session
      that ends without a recorded outcome is itself a finding; this is that
      finding, captured within one host cycle so the silent death is never
      mistaken for a clean finish.
    exit_criteria:
      - "the cause of delegate @ID@'s silent exit is identified (prompt drift, forge teardown race, or harness crash) and recorded"
      - "a mitigation lands (tighter surgical prompt, liveness/keepalive, or a forge-side status) or this is consciously accepted with rationale"
    events:
      - type: filed
        ts: "@TS@"
        agent_id: delegate-outcome-sweep
        host: linux_mutable
        summary: "Auto-filed: delegate @ID@ died without a recorded outcome (assigned @ORDER@)."
]]
local function file_silent_death(id, order)
    local plan = plan_binary()
    local next_order, why = "", "no plan binary"
    if plan ~= "" then
        local code, o, err = run{ plan, "next-order" }
        why = "exit " .. code .. ": " .. text.trim(err)
        if code == 0 then next_order = o:match("[^\r\n]+") or "" end
    end
    if next_order == "" then refuse("no-next-order", "sweep: could not allocate next-order to file silent death (" .. why .. ")") end
    local ts = now()
    local path = "plan/index.d/" .. ts:gsub("[-:]", ""):lower() .. "-delegate-silent-death-" .. id .. ".yaml"
    local values = { ID = id, ORDER = order, NEXT = next_order, TS = ts }
    fs.write(path, (FRAGMENT:gsub("@(%u+)@", values)))
    out.line("filed:died-without-outcome " .. id .. " " .. order .. " " .. next_order .. " " .. path)
end

-- ------------------------------------------------------------------ commands
local CMD = {}

function CMD.token(args)
    if #args ~= 2 then refuse("usage", "usage: token <id> <disposition>") end
    out.line("delegate-outcome:" .. args[1] .. ":" .. args[2])
    done("token")
end

function CMD.register(args)
    local o = options("register", args, { id = true, order = true, ["alive-cmd"] = true, ["ledger-glob"] = true })
    local id, order = check_id("register", need("register", o, "id")), need("register", o, "order")
    local glob = o["ledger-glob"] or ""
    local alive = o["alive-cmd"] or ""
    for name, v in pairs{ order = order, ["alive-cmd"] = alive, ["ledger-glob"] = glob } do
        if v:find("[\r\n]") then refuse("usage", "register: --" .. name .. " must be one line") end
    end
    write_rec(rec_path(id), table.concat({
        "id=" .. id,
        "order=" .. order,
        "launched_at=" .. now(),
        "alive_cmd=" .. (alive ~= "" and alive or ":default:"),
        "ledger_glob=" .. (glob ~= "" and glob or GLOB),
        "filed=no",
    }, "\n") .. "\n")
    out.line("registered:" .. id .. " " .. order)
    done("registered")
end

function CMD.reconcile(args)
    local o = options("reconcile", args, { id = true })
    local id = check_id("reconcile", need("reconcile", o, "id"))
    local rec = read_rec(rec_path(id))
    if not rec then refuse("not-registered", "reconcile: no registered run for id=" .. id) end
    done(reconcile(id, rec))
end

function CMD.sweep(args)
    local dry = options("sweep", args, { ["dry-run"] = "flag" })["dry-run"]
    local paths = {}
    if (run{ "test", "-d", STATE }) == 0 then
        local code, listing, err = run{ "find", STATE, "-maxdepth", "1", "-name", "*.rec" }
        if code ~= 0 then cannot("registry-read", "cannot list " .. STATE .. ": " .. err) end
        for p in lines(listing) do paths[#paths + 1] = p end
    end
    table.sort(paths)
    if #paths == 0 then
        out.line("sweep:no-registered-runs")
        done("sweep:runs=0")
    end
    local deaths = 0
    for _, path in ipairs(paths) do
        local rec = read_rec(path)
        if not rec or not rec.id then cannot("registry-read", "cannot read a run from " .. path) end
        local id, order = check_id("sweep", rec.id), rec.order or ""
        local what = reconcile(id, rec)
        if what == "died-without-outcome" then
            deaths = deaths + 1
            if rec.filed == "yes" then
                out.line("already-filed:" .. id .. " " .. order)
            elseif dry then
                out.line("would-file:died-without-outcome " .. id .. " " .. order)
            else
                file_silent_death(id, order)
                -- Marked so that a later cycle does not file it again (1135-z8gn).
                write_rec(path, (("\n" .. rec.body):gsub("\nfiled=no\n", "\nfiled=yes\n"):sub(2)))
            end
        elseif what == "finished-with-evidence" and not dry then
            -- Terminal and recorded: retired, or it would be swept forever.
            if run{ "rm", "-f", "--", path } ~= 0 then cannot("registry-write", "cannot remove " .. path) end
        end
    end
    done("sweep:runs=" .. #paths .. ":died=" .. deaths)
end

-- Append a local-delegate outcome event whose summary carries the token
--   local-delegate:<model>:<quant>:<order>:<disposition>:<avoided>:<retries>
-- local-delegate-ladder.lua owns that grammar. --harness-verdict takes the
-- local-delegate.sh verdict line: retries default to rounds-1, and a verdict
-- that is not ok cannot be recorded as accepted.
CMD["local-record"] = function(args)
    local o = options("local-record", args, { model = true, quant = true, order = true, disposition = true,
        ["tokens-avoided"] = true, retries = true, ["harness-verdict"] = true, agent = true, host = true, ["dry-run"] = "flag" })
    local function val(name, default) local v = o[name] or ""; return v ~= "" and v or default end
    local harness, retries = val("harness-verdict", ""), val("retries")
    if harness:sub(1, 3) == "ok:" then
        local rounds = tonumber(harness:match(".*:rounds=(%d+)"))
        if not retries and rounds then retries = tostring(math.max(rounds - 1, 0)) end
    elseif harness ~= "" and o.disposition == "accepted" then
        refuse("usage", "local-record: harness verdict is not ok (" .. harness .. "); it cannot be recorded as accepted")
    end
    local plan = plan_binary()
    if plan == "" then refuse("no-plan-binary", "local-record: no plan binary (cargo build --release -p tillandsias-plan)") end
    local code, stdout, stderr = run{ plan, "script", "run", "scripts/lua/local-delegate-ladder.lua", "--", "token",
        o.model or "", o.quant or "", o.order or "", o.disposition or "", val("tokens-avoided", "0"), retries or "0" }
    if code ~= 0 then refuse("local-record:bad-token", text.trim(stdout .. stderr), 1) end
    local token = stdout:match("[^\r\n]+")
    if not o["dry-run"] then
        local summary = "target/delegate-outcome." .. time.now_ms() .. "." .. math.random(100000, 999999)
        fs.write(summary, "local-delegate outcome " .. token .. "\n")
        local argv = { plan, "append-event", o.order, "local-delegate-outcome", "--summary-file", ROOT .. "/" .. summary,
            "--ts", now(), "--agent", val("agent", setting("TILLANDSIAS_AGENT_ID", "frontier-session")) }
        if val("host") then argv[#argv + 1] = "--host"; argv[#argv + 1] = o.host end
        local rc, so, se = run(argv)
        run{ "rm", "-f", "--", summary }
        if rc ~= 0 then refuse("local-record:append-failed", text.trim(so .. se), 1) end
        for line in lines(so) do out.line(line) end
    end
    out.line(token)
    done("local-record")
end

local args = {}
for i = 2, #arg do args[#args + 1] = arg[i] end
if not arg[1] then refuse("usage", "usage: {register|reconcile|sweep|token|local-record} ...") end
local cmd = CMD[arg[1]]
if not cmd then refuse("usage", "unknown subcommand: " .. arg[1]) end
cmd(args)
