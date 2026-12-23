#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_DESLOP_LEDGER_DIR TILLANDSIAS_DESLOP_CURRENT_ORDER TILLANDSIAS_DESLOP_NOW TILLANDSIAS_DESLOP_HOST TILLANDSIAS_PLAN_BIN PATH HOME CARGO_TARGET_DIR
-- @trace order:829-dkuc, order:2664-fm7u, spec:methodology-accountability
--
-- check-deslop-due.lua — the de-slop sweep's TRIGGER CLOCK. Ported from
-- scripts/check-deslop-due.sh (2664-fm7u): every verdict line, exit code, seam
-- and ledger byte is unchanged. The .sh's `fixture` subcommand is now
-- scripts/lua/test-check-deslop-due.lua, bound in litmus:deslop-due-clock-shape
-- (it ran nowhere before).
--
-- Answers exactly one question: has enough WORK happened since the last de-slop
-- sweep that another one is worth running? It does not run the sweep, judge its
-- output, or gate a build; it is a scheduler input the meta-orchestration cycle
-- consults (skills/meta-orchestration/SKILL.md, "De-slop sweep clock").
--
-- THE RULE (operator ruling; do not redesign here):
--   DUE when   (current_order - order_at_last_sweep) >= 200      [event count]
--   FLOOR      never twice inside 48h                            [burst guard]
--   CEILING    none. Deliberate.
--
-- EVENT-COUNTED, NOT CALENDAR-COUNTED. `tillandsias-plan next-order` is a
-- monotone, collision-free, side-effect-free counter that advances with WORK,
-- the thing that accumulates the slop. A quiet week should not trigger a sweep;
-- a 900-commit burst should. The 48h floor exists because 200 orders can land
-- in an afternoon of packet-splitting, and a second sweep that day would
-- re-examine the first one's rows.
--
-- WHY THERE IS NO CALENDAR CEILING, the part a future editor will be tempted to
-- "fix": the sweep retires itself on red:two-sweeps-zero-confirmed. A quiet
-- fortnight under a ceiling fires two sweeps over a queue that accumulated
-- nothing, both confirm zero (correctly), and the kill rule retires the
-- reconciler for doing nothing wrong. Time-decaying slop already has its own
-- TTLs (expire-claims, component_freshness).
--
-- CALIBRATION (first real sweep, 2026-08-19, 345bb8ed): 51 of 410 rows, 12.4%,
-- against a modelled ~50%; that pass drained accumulated stock. Steady-state
-- yield will be far lower, so two consecutive near-zero sweeps is NORMAL for a
-- healthy queue. The kill rule must count only sweeps that EXAMINED rows, which
-- is why `record` refuses without --examined and --confirmed.
--
-- THE MARKER IS COMMITTED, NOT A HOST-LOCAL DOTFILE: "when did the last sweep
-- run" is a fleet-wide fact. One file per host, plan/deslop-sweeps.d/<host>.md,
-- so hosts append without conflicts; the reader folds every file and takes the
-- highest order= as the delta anchor and the latest heading as the floor. No
-- forge exemption: the input is a committed ledger a forge has a full copy of.
--
-- GRAMMAR (exactly one line on stdout):
--   ok:deslop-due:order=<n> last=<n> delta=<n> hours=<n> reason=event-count
--   ok:deslop-due:order=<n> last=none delta=none hours=none reason=no-record
--   ok:deslop-not-due:order=<n> last=<n> delta=<n> hours=<n> reason=under-threshold
--   ok:deslop-not-due:order=<n> last=<n> delta=<n> hours=<n> reason=floor-48h
--   ok:deslop-recorded:order=<n> host=<h> examined=<n> confirmed=<n>
--   fail:deslop-due:<reason>[:<detail>]
-- fail: is reserved for CANNOT COMPUTE. "due" and "not due" are both the clock
-- working, and every ok: line carries the numbers it decided on.
--
-- EXIT CODES — THE POLARITY IS INVERTED RELATIVE TO THE NAME, on purpose:
--   0 not due    1 due    2 cannot compute / usage
-- The healthy steady state ("nothing to do") stays at 0, as in
-- check-daily-maintenance. Caller idiom:
--   if ! tillandsias-plan script run scripts/lua/check-deslop-due.lua; then run_the_sweep; fi
-- A caller that cannot afford to be wrong branches on the verdict token
-- (deslop-due vs deslop-not-due). The fixture pins both tokens and codes.
--
-- Usage: tillandsias-plan script run scripts/lua/check-deslop-due.lua [-- check]
--        ... -- record --examined <n> --confirmed <n> [--findings n] [--retracted n]
--                      [--filed n] [--net-lines ±n] [--order n] [--host h]
--        ... -- show
-- Seams: TILLANDSIAS_DESLOP_LEDGER_DIR (ledger directory, inside the checkout),
--        TILLANDSIAS_DESLOP_CURRENT_ORDER (skips the binary),
--        TILLANDSIAS_DESLOP_NOW (ISO-UTC "now"), TILLANDSIAS_DESLOP_HOST.

local THRESHOLD_ORDERS = 200      -- not overridable: a clock whose threshold a caller can dial is not a clock
local FLOOR_SECONDS = 172800      -- 48h

local function fail(why) verdict.emit("fail:deslop-due:" .. why, 2) end
local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then fail("no-repo-root") end
local DIR = getenv("TILLANDSIAS_DESLOP_LEDGER_DIR") or (ROOT .. "/plan/deslop-sweeps.d")
-- fs.* takes checkout-relative paths; an absolute one inside the checkout is fine.
local function rel(p)
    if p:sub(1, #ROOT + 1) == ROOT .. "/" then return p:sub(#ROOT + 2) end
    return p
end

-- ISO-UTC to epoch, by days-from-civil: no date(1) dialect question at all (803-bqte).
local function iso_to_epoch(s)
    local y, mo, d, h, mi, se = (s or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
    if not y then return nil end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    if mo <= 2 then y = y - 1 end
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local doy = (153 * (mo + (mo > 2 and -3 or 9)) + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return (era * 146097 + doe - 719468) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se)
end

local function now_iso()
    local v = getenv("TILLANDSIAS_DESLOP_NOW")
    if v then return v end
    local c = time.iso_utc()   -- 20261207t144808z
    local y, mo, d, h, mi, s = c:match("^(%d%d%d%d)(%d%d)(%d%d)[tT](%d%d)(%d%d)(%d%d)[zZ]$")
    if not y then return c end
    return string.format("%s-%s-%sT%s:%s:%sZ", y, mo, d, h, mi, s)
end

local function is_uint(v) return v ~= nil and v:match("^%d+$") ~= nil end
local function is_int(v) return v ~= nil and v:match("^%-?%d+$") ~= nil end

-- Shell helper: run a snippet under the same bash the plan-binary probe expects.
local SH
do
    local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
    local ep = text.trim(r.stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then SH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    SH = SH or "bash"
end

-- The current order: the numeric prefix of `next-order`. Resolved through the
-- shared probe (an executable bit is a claim, running the binary is evidence).
local function current_order()
    local v = getenv("TILLANDSIAS_DESLOP_CURRENT_ORDER")
    if v then return v end
    local pr = proc.run{ argv = { SH, "-s" }, cwd = ROOT, timeout_ms = 60000,
        stdin = '. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || exit 1\n'
            .. 'plan_binary_has "$p" next-order || exit 2\nprintf "%s" "$p"\n' }
    local plan = text.trim(pr.stdout or "")
    if pr.code == 1 or (pr.code == 0 and plan == "") then
        fail("no-plan-binary:no runnable tillandsias-plan (see scripts/plan-binary-probe.sh)")
    elseif pr.code ~= 0 then
        -- A binary that predates the subcommand is HOST STATE, not a finding (702-68zj).
        fail("stale-plan-binary:this binary does not carry next-order")
    end
    local r = proc.run{ argv = { plan, "next-order" }, cwd = ROOT, timeout_ms = 60000 }
    local tok = (text.trim(r.stdout or "")):match("^([^%-]*)")
    if r.code ~= 0 or not is_uint(tok) then fail("unreadable-order:next-order did not print a numeric prefix") end
    return tok
end

local function ledger_files()
    local ok, names = pcall(fs.list, rel(DIR))
    local out = {}
    if ok and names then
        table.sort(names)
        for _, n in ipairs(names) do
            if n:match("%.md$") and n ~= "README.md" then out[#out + 1] = n end
        end
    end
    return out
end

-- One {ts, order} per well-formed record; the first malformed one is returned
-- as "<file>:<line>". Fields are space-split and anchored, so a record may grow
-- new fields in any order.
local function scan()
    local recs = {}
    for _, name in ipairs(ledger_files()) do
        local path = DIR .. "/" .. name
        local ts, ln = nil, 0
        for line in ((fs.read(rel(path)) or ""):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
            ln = ln + 1
            if line:sub(1, 3) == "## " then
                ts = line:match("^## (%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ) [^ ]+$")
            elseif line:find("^DESLOP%-SWEEP:") then
                local ord
                local first = true
                for f in line:gmatch("%S+") do
                    if not first and f:match("^order=%d+$") then ord = f:sub(7) end
                    first = false
                end
                if not ts or not ord then return nil, path .. ":" .. ln end
                recs[#recs + 1] = { ts = ts, order = tonumber(ord) }
            end
        end
    end
    return recs
end

local function host_label()
    local h = getenv("TILLANDSIAS_DESLOP_HOST")
    if h then return h end
    -- ONE host label for the fleet: the shared probe mo-full-attest.lua also uses (743-mgf3).
    local r = proc.run{ argv = { SH, "-s" }, cwd = ROOT, timeout_ms = 30000,
        stdin = '. scripts/agent-identity.sh 2>/dev/null && command -v tillandsias_node_name >/dev/null 2>&1 && tillandsias_node_name\n' }
    h = text.trim(r.stdout or "")
    if h == "" then
        local u = proc.run{ argv = { "uname", "-n" }, timeout_ms = 10000 }
        h = (text.trim(u.stdout or "")):lower():match("^([^%.]*)") or ""
    end
    return h
end

local function do_check()
    local cur = current_order()
    if not is_uint(cur) then fail("unreadable-order:" .. cur) end
    cur = tonumber(cur)
    local recs, bad = scan()
    -- Present but unparseable is CANNOT COMPUTE, never "no record" and never "current".
    if not recs then fail("unparseable-record:" .. bad) end
    if #recs == 0 then
        verdict.emit("ok:deslop-due:order=" .. cur .. " last=none delta=none hours=none reason=no-record", 1)
    end
    -- Highest order anchors the DELTA; latest timestamp anchors the FLOOR.
    local last_order, last_ts = recs[1].order, recs[1].ts
    for _, r in ipairs(recs) do
        if r.order > last_order then last_order = r.order end
        if r.ts > last_ts then last_ts = r.ts end
    end
    local now = now_iso()
    local now_e = iso_to_epoch(now)
    if not now_e then fail("unreadable-clock:" .. now) end
    local last_e = iso_to_epoch(last_ts)
    if not last_e then fail("unparseable-timestamp:" .. last_ts) end
    local delta = cur - last_order
    local elapsed = now_e - last_e
    local hours = elapsed // 3600
    if elapsed < 0 then hours = -((-elapsed) // 3600) end   -- bash truncates toward zero
    local nums = string.format("order=%d last=%d delta=%d hours=%d", cur, last_order, delta, hours)
    if delta < THRESHOLD_ORDERS then verdict.emit("ok:deslop-not-due:" .. nums .. " reason=under-threshold", 0) end
    if elapsed < FLOOR_SECONDS then verdict.emit("ok:deslop-not-due:" .. nums .. " reason=floor-48h", 0) end
    verdict.emit("ok:deslop-due:" .. nums .. " reason=event-count", 1)
end

local function do_record(args)
    local o = {}
    local i = 1
    while i <= #args do
        local k = args[i]
        local key = ({ ["--examined"] = "examined", ["--confirmed"] = "confirmed", ["--findings"] = "findings",
            ["--retracted"] = "retracted", ["--filed"] = "filed", ["--net-lines"] = "net_lines",
            ["--order"] = "order", ["--host"] = "host" })[k]
        if key then o[key] = args[i + 1] or ""; i = i + 2 else i = i + 1 end
    end
    -- EXAMINED AND CONFIRMED ARE MANDATORY: the kill rule counts only sweeps that
    -- examined rows. The refusal prints the argv that works (801-ajcd).
    if not is_uint(o.examined) or not is_uint(o.confirmed) then
        fail("record-needs-evidence:usage: check-deslop-due.lua -- record --examined <rows-this-sweep-actually-looked-at> --confirmed <findings-that-led-to-a-deletion-or-an-armed-guard> [--findings n] [--retracted n] [--filed n] [--net-lines n] [--host h]; the kill rule counts only sweeps that examined new rows, so a record missing either number cannot be counted")
    end
    for _, k in ipairs{ "findings", "retracted", "filed" } do
        if o[k] and o[k] ~= "" and not is_uint(o[k]) then fail("record-non-numeric:" .. o[k]) end
    end
    if o.net_lines and o.net_lines ~= "" and not is_int(o.net_lines) then fail("record-non-numeric:" .. o.net_lines) end
    local order = (o.order and o.order ~= "") and o.order or current_order()
    if not is_uint(order) then fail("record-non-numeric:" .. order) end
    local ts = now_iso()
    if not iso_to_epoch(ts) then fail("unreadable-clock:" .. ts) end
    local host = (o.host and o.host ~= "") and o.host or host_label()
    if host == "" or not host:match("^[%w%._%-]+$") then fail("bad-host-label:" .. host) end

    local line = "DESLOP-SWEEP: order=" .. order .. " examined=" .. o.examined .. " confirmed=" .. o.confirmed
    for _, k in ipairs{ "findings", "retracted", "filed", "net_lines" } do
        if o[k] and o[k] ~= "" then line = line .. " " .. k .. "=" .. o[k] end
    end

    local ledger = DIR .. "/" .. host .. ".md"
    local prior = ""
    local okm = pcall(fs.mkdir, rel(DIR))
    if not okm then fail("unwritable-ledger:" .. ledger) end
    if fs.exists(rel(ledger)) then
        prior = fs.read(rel(ledger)) or ""
    else
        prior = "# De-slop sweep ledger — " .. host .. ".md (see scripts/lua/check-deslop-due.lua)\n"
            .. "# One record per completed sweep, appended by: check-deslop-due.lua -- record\n"
            .. "# Grammar: DESLOP-SWEEP: order=<n> examined=<n> confirmed=<n> [findings=<n>] [retracted=<n>] [filed=<n>] [net_lines=<±n>]\n"
            .. "# Read by: check-deslop-due.lua (check) — highest order= is the delta anchor, latest heading is the 48h floor.\n"
    end
    -- An unwritable ledger must be loud: a silent "success" anchors the clock to
    -- the previous sweep forever.
    local okw = pcall(fs.write, rel(ledger), prior .. "\n## " .. ts .. " " .. host .. "\n" .. line .. "\n")
    if not okw then fail("unwritable-ledger:" .. ledger) end
    verdict.emit("ok:deslop-recorded:order=" .. order .. " host=" .. host .. " examined=" .. o.examined
        .. " confirmed=" .. o.confirmed, 0)
end

local args = {}
for _, a in ipairs(arg or {}) do args[#args + 1] = a end
local sub = args[1] or "check"
if sub == "" then sub = "check" end
if sub == "check" then
    do_check()
elseif sub == "record" then
    table.remove(args, 1)
    do_record(args)
elseif sub == "show" then
    -- Human affordance, deliberately outside the pinned grammar.
    local files = ledger_files()
    for _, n in ipairs(files) do
        print("== " .. DIR .. "/" .. n)
        print(((fs.read(rel(DIR .. "/" .. n)) or ""):gsub("\n$", "")))
    end
    if #files == 0 then print("(no sweep records under " .. DIR .. ")") end
    verdict.emit("ok:deslop-show:" .. #files .. " file(s)", 0)
else
    fail("usage:check-deslop-due.lua -- [check|record --examined <n> --confirmed <n> [--findings n] [--retracted n] [--filed n] [--net-lines n] [--order n] [--host h]|show]")
end
