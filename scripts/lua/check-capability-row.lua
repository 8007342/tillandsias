#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME HOSTNAME OSTYPE TMPDIR CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_WORKSTATION TILLANDSIAS_HOST_KIND TILLANDSIAS_AGENT TILLANDSIAS_AGENT_ID TILLANDSIAS_ETC_HOSTNAME TILLANDSIAS_FORGE_CONTEXT TILLANDSIAS_CAPABILITY_ROW_MAX_AGE TILLANDSIAS_CAPABILITY_ROW_NOW TILLANDSIAS_CAPABILITY_COMMITTED_MATRIX TILLANDSIAS_CAPABILITY_LIVE_MATRIX TILLANDSIAS_CAPABILITY_LIVE_UNRUNNABLE
-- @trace order:850-bif2, order:859-b2zc, order:889-ewvt, order:1159-g96c, order:1165-xkjh, order:2790-6788, spec:accel-capability-probe
--
-- check-capability-row.lua — is THIS host visible, and current, in the capability matrix?
-- Ported from scripts/check-capability-row.sh (stage 1 2790-6788, stage 2 2807-srgq), which
-- is retired. scripts/lua/test-check-capability-row.lua holds the .sh fixture's 26 scenarios,
-- each on its pinned verdict. The rationale for every rule (850-bif2 visibility, 889-ewvt
-- truth against a live probe, 1159-g96c/1165-xkjh per-locus rows) is in the .sh's comments:
-- `git show c9b28c7e8:scripts/check-capability-row.sh`. Summary of the verdicts:
--
--   ok:capability-row-current:<host>       row agrees with a live probe and is < MAX_AGE old
--   ok:capability-row-reported:<host>      the probe cannot run here; the newest row is not expired
--   due:no-capability-row:<host>           no row for this host (or this locus, on forge/windows)
--   stale:capability-row-drifted:<host>:row-only=<set>,probe-only=<set>   (drift outranks age)
--   stale:capability-row-expired:<host>:age=<n>s
--   unavailable:<why>                      exit 2: nothing was judged
--
-- Usage: tillandsias-plan script run scripts/lua/check-capability-row.lua

local shell = require "common.shell"
local cproc = require "common.proc"

local function finish(line, rc) verdict.emit(line, rc) end
local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

-- Plan binary and identity come from the SHARED helpers (859-b2zc), never an inline chain.
local id = shell.run("capability-row-identity", [==[
. scripts/plan-binary-probe.sh
. scripts/agent-identity.sh
p="$(resolve_plan_binary)" || p=""
printf 'plan=%s\n' "$p"
printf 'platform=%s\n' "$(tillandsias_agent_platform)"
printf 'host=%s\n' "$(tillandsias_lower "$(tillandsias_agent_workstation)")"
]==], { strict = false, timeout_ms = 60000,
    -- HOSTNAME is an identity source (agent-identity.sh rung 3). The child gets an
    -- allowlisted environment, and a bash that does not inherit HOSTNAME sets its own
    -- from the kernel, so an empty or overridden caller value was silently replaced.
    -- Forwarded as given, empty included (2807-srgq: caught when the host-resolution
    -- fixture first drove the Lua).
    env = { HOSTNAME = env.get("HOSTNAME") } })
local kv = {}
for l in ((id.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
    local k, v = l:match("^(%w+)=(.*)$"); if k then kv[k] = v end
end
local PLAN = kv.plan or ""
if PLAN == "" then finish("unavailable:no-runnable-plan-binary", 2) end
if not getenv("TILLANDSIAS_WORKSTATION") and kv.platform == "forge" then
    log.raw("[check-capability-row] This forge has no stable identity: TILLANDSIAS_WORKSTATION is unset and every other source (HOSTNAME, /etc/hostname, uname -n) reports the container id, which changes on every launch. Publishing under it would add a matrix row per container. Export TILLANDSIAS_WORKSTATION with the forge's fleet name before asking it to publish.")
    finish("unavailable:forge-identity-ephemeral", 2)
end
local host = kv.host or ""
if host == "" then finish("unavailable:host-unresolvable", 2) end
local MAX_AGE = tonumber(getenv("TILLANDSIAS_CAPABILITY_ROW_MAX_AGE") or "604800") or 604800

-- Days-from-civil, the same arithmetic as the .sh's awk (no date(1) dialects).
local function iso_to_epoch(s)
    if not s or not s:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then return nil end
    local y, m, d = tonumber(s:sub(1, 4)), tonumber(s:sub(6, 7)), tonumber(s:sub(9, 10))
    if m <= 2 then y = y - 1 end
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(s:sub(12, 13)) * 3600 + tonumber(s:sub(15, 16)) * 60 + tonumber(s:sub(18, 19))
end
local function now_epoch()
    local n = getenv("TILLANDSIAS_CAPABILITY_ROW_NOW")
    if n then return tonumber(n) or 0 end
    return time.now_ms() // 1000
end

-- A fixture matrix lives outside the checkout, where fs cannot read: cat it.
local function cat(path)
    local r = shell.run("capability-row-cat", 'cat "$1"\n', { args = { path }, strict = false, timeout_ms = 30000 })
    if r.outcome ~= "ran" or r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function committed_matrix()
    local f = getenv("TILLANDSIAS_CAPABILITY_COMMITTED_MATRIX")
    if f then return cat(f) end
    local r = cproc.run{ argv = { PLAN, "capability-matrix" }, timeout_ms = 120000 }
    if r.outcome ~= "ran" or r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function live_matrix()
    if getenv("TILLANDSIAS_CAPABILITY_LIVE_UNRUNNABLE") then return nil end
    local f = getenv("TILLANDSIAS_CAPABILITY_LIVE_MATRIX")
    if f then return cat(f) end
    -- 889-ewvt: the probe's fragment, folded by the plan binary in a throwaway index.
    local r = shell.run("capability-row-live-probe", [==[
d="$(mktemp -d)" || exit 1
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/plan/index.d" && printf 'packets: []\n' >"$d/plan/index.yaml" \
  && "$1" script run --helper scripts/lua/host-capability-probe.lua -- --fragment >"$d/plan/index.d/live.yaml" 2>/dev/null \
  && [ -s "$d/plan/index.d/live.yaml" ] || exit 1
"$1" --index "$d/plan/index.yaml" capability-matrix 2>/dev/null
]==], { args = { PLAN }, strict = false, timeout_ms = 300000 })
    if r.outcome ~= "ran" or r.code ~= 0 then return nil end
    return r.stdout or ""
end

local function lines(t) local a = {}; for l in (t .. "\n"):gmatch("([^\n]*)\n") do a[#a + 1] = l end; return a end
local function starts(s, p) return s:sub(1, #p) == p end
local function field(l, key)  -- awk default FS: whitespace-separated fields
    for f in l:gmatch("%S+") do if starts(f, key .. ":") then return f:sub(#key + 2) end end
end
local function first_field(t, prefix, key)
    for _, l in ipairs(lines(t)) do if starts(l, prefix) then return field(l, key) end end
end
local function row_schedulable(t, h, locus)
    local pre, inrow, seen, set = "host:" .. h .. "\tlocus:" .. locus .. "\t", false, {}, {}
    for _, l in ipairs(lines(t)) do
        if starts(l, pre) then inrow = true
        elseif starts(l, "host:") then inrow = false
        elseif inrow and starts(l, "  schedulable: ") then
            local v = l:sub(16)
            if v ~= "none" and v ~= "" and not seen[v] then seen[v] = true; set[#set + 1] = v end
        end
    end
    table.sort(set)
    return #set == 0 and "-" or table.concat(set, "+")
end
local function newest_row_ts(t, h)
    local best
    for _, l in ipairs(lines(t)) do
        if starts(l, "host:" .. h .. "\t") then
            for f in l:gmatch("%S+") do
                if starts(f, "ts:") then local v = f:sub(4); if not best or v > best then best = v end end
            end
        end
    end
    return best
end
local function set_minus(a, b)
    if a == "-" then return "-" end
    local inb, o = {}, {}
    for x in b:gmatch("[^+]+") do inb[x] = true end
    for x in a:gmatch("[^+]+") do if not inb[x] then o[#o + 1] = x end end
    return #o == 0 and "-" or table.concat(o, "+")
end
local function has_prefix_line(t, p) for _, l in ipairs(lines(t)) do if starts(l, p) then return true end end; return false end
local function age_of(ts)
    local e = ts and iso_to_epoch(ts)
    if not e or e < 0 then return nil end
    local a = now_epoch() - e
    return a < 0 and 0 or a
end

local matrix = committed_matrix()
if not matrix then finish("unavailable:capability-matrix-failed", 2) end
if not has_prefix_line(matrix, "host:" .. host .. "\t") then finish("due:no-capability-row:" .. host, 1) end

local live = live_matrix()
if not live then
    -- 1165-xkjh: the newest row decides, and an unreachable remedy is named as unreachable.
    local a = age_of(newest_row_ts(matrix, host))
    if a and a > MAX_AGE then
        log.raw("check-capability-row: the remedy for this verdict is a fresh probe publish, and this guard's own probe could not run at this locus — publishing here needs a tillandsias binary that executes in this context (1165-xkjh)")
        finish("stale:capability-row-expired:" .. host .. ":age=" .. a .. "s", 1)
    end
    finish("ok:capability-row-reported:" .. host, 0)
end

local locus = first_field(live, "host:" .. host .. "\t", "locus")
if not locus or locus == "" then finish("unavailable:live-row-has-no-locus", 2) end
if not has_prefix_line(matrix, "host:" .. host .. "\tlocus:" .. locus .. "\t") then
    local lk = first_field(live, "host:" .. host .. "\t", "kind")
    if env.get("TILLANDSIAS_HOST_KIND") == "forge" or lk == "windows" then finish("due:no-capability-row:" .. host, 1) end
    log.raw("check-capability-row: this run derived locus '" .. locus .. "' by fallback, and " .. host .. " publishes at other loci — publishing from here would mint a new locus for a machine that is not one. Nothing is asked of this context (1159-g96c)")
    finish("unavailable:locus-not-published", 2)
end

local cs, ls = row_schedulable(matrix, host, locus), row_schedulable(live, host, locus)
if cs ~= ls then
    finish("stale:capability-row-drifted:" .. host .. ":row-only=" .. set_minus(cs, ls) .. ",probe-only=" .. set_minus(ls, cs), 1)
end
local a = age_of(first_field(matrix, "host:" .. host .. "\tlocus:" .. locus .. "\t", "ts"))
if a and a > MAX_AGE then finish("stale:capability-row-expired:" .. host .. ":age=" .. a .. "s", 1) end
finish("ok:capability-row-current:" .. host, 0)
