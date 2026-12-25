#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_CHECK_LOG_INDEX
-- @trace spec:ci-release, order:888-vgs8, order:1185-9qx6, order:2741-u47a
--
-- record-ci-phase-result.lua — the Lua port of scripts/record-ci-phase-result.sh
-- (2741-u47a). Appends ONE JSON record for a CI phase's verdict to the
-- convergence check-log index (the rule inlined below), the record
-- check-release-tier-freshness.lua reads. The shell original needed jq and a
-- sha256sum-or-shasum fallback (a darwin difference); this needs neither.
--
-- Usage: tillandsias-plan script run scripts/lua/record-ci-phase-result.lua --
--          <run-id> <phase> <check-id> <status> [log] [duration_ms] [--root <checkout>]
-- Record: {ci_run_id, ci_phase, check_id, status, source_log, archived_log,
--          sha256 (of the log, "" when absent), duration_ms}
-- Verdict: ok:record-ci-phase:<run-id>:<phase>:<status>
--   | refused:record-ci-phase:<why> (exit 2, bad arguments)
--   | could-not-run:record-ci-phase:<why> (exit 3)

-- 888-vgs8 / 2741-u47a: where the check log lives. Inlined (not a lib/ require)
-- because fixtures run this script inside scratch checkouts that carry no lib/.
-- TILLANDSIAS_CHECK_LOG_INDEX wins verbatim; else <root>/.cache/convergence/
-- check-logs.jsonl, adopting a legacy target/ index ONCE by copy.
local function count_lines(s)
    local n = 0
    for _ in (s or ""):gmatch("[^\n]*\n") do n = n + 1 end
    if s and #s > 0 and s:sub(-1) ~= "\n" then n = n + 1 end
    return n
end

local function resolve_check_log_index(root)
    local override = env.get("TILLANDSIAS_CHECK_LOG_INDEX")
    if override and override ~= "" then return override, nil end
    local index = root .. "/.cache/convergence/check-logs.jsonl"
    local legacy = root .. "/target/convergence/check-logs.jsonl"
    if not fs.exists(index) and fs.exists(legacy) then
        local body = fs.read(legacy)
        local ok = body ~= nil and pcall(fs.mkdir, root .. "/.cache/convergence")
            and pcall(fs.write, index, body)
        if ok then
            return index, "note:check-log-index:adopted-legacy:" .. count_lines(body)
        end
        -- The path is still the right one, and the next writer creates it.
        return index, "warn:check-log-index:adopt-failed:" .. legacy .. " -> " .. index
    end
    return index, nil
end

local raw = arg or {}
local args, root = {}, nil
local i = 1
while i <= #raw do
    if raw[i] == "--root" then root = raw[i + 1]; i = i + 2
    else args[#args + 1] = raw[i]; i = i + 1 end
end
if #args < 4 then
    verdict.emit("refused:record-ci-phase:usage: record-ci-phase-result.lua <run-id> <phase> <check-id> <status> [log] [duration_ms]", 2)
end
local RUN_ID, PHASE, CHECK_ID, STATUS = args[1], args[2], args[3], args[4]
local LOG, DURATION = args[5] or "", args[6] or "0"

if not RUN_ID:match("^local%-ci%-%d%d%d%d%d%d%d%dT%d%d%d%d%d%dZ$") then
    verdict.emit("refused:record-ci-phase:run-id '" .. RUN_ID .. "' is not local-ci-YYYYMMDDTHHMMSSZ", 2)
end
local PHASES = { ["pre-build"] = true, build = true, ["post-build"] = true, runtime = true, install = true, all = true }
if not PHASES[PHASE] then verdict.emit("refused:record-ci-phase:unknown phase '" .. PHASE .. "'", 2) end
local STATUSES = { pass = true, fail = true, skipped = true }
if not STATUSES[STATUS] then
    verdict.emit("refused:record-ci-phase:status '" .. STATUS .. "' is not pass|fail|skipped", 2)
end
local duration_ms = DURATION:match("^%d+$") and tonumber(DURATION) or 0

if not root or root == "" then
    local r = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 10000 }
    root = text.trim(r.stdout or "")
    if r.code ~= 0 or root == "" then
        verdict.emit("could-not-run:record-ci-phase:checkout root unreachable", 3)
    end
end
local INDEX, note = resolve_check_log_index(root)
if note then log.raw(note .. "\n") end
local dir = INDEX:match("^(.*)/[^/]*$") or "."
if not pcall(fs.mkdir, dir) then
    verdict.emit("could-not-run:record-ci-phase:cannot create " .. dir, 3)
end

local sha = ""
if LOG ~= "" and fs.exists(LOG) then
    local body = fs.read(LOG)
    if body then sha = hash.sha256(body) end
end

local record = json.encode({
    ci_run_id = RUN_ID, ci_phase = PHASE, check_id = CHECK_ID, status = STATUS,
    source_log = LOG, archived_log = LOG, sha256 = sha, duration_ms = duration_ms,
})
local prior = fs.exists(INDEX) and (fs.read(INDEX) or "") or ""
if prior ~= "" and prior:sub(-1) ~= "\n" then prior = prior .. "\n" end
if not pcall(fs.write, INDEX, prior .. record .. "\n") then
    verdict.emit("could-not-run:record-ci-phase:append to " .. INDEX .. " failed", 3)
end
verdict.emit("ok:record-ci-phase:" .. RUN_ID .. ":" .. PHASE .. ":" .. STATUS, 0)
