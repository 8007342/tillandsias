#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2879-9nhb, spec:default-image, spec:forge-as-only-runtime
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @env-profile podman
-- @env-inherit XDG_CACHE_HOME XDG_STATE_HOME DISPLAY WAYLAND_DISPLAY USER
--
-- forge-diagnostics-annex.lua — NON-BLOCKING diagnostics annex for slow E2E /
-- runtime-litmus forge launches. Ported from forge-diagnostics-annex.sh.
--
-- Contract (methodology/forge-diagnostics.yaml piggyback_protocol):
--   * a slow E2E run that already launched a forge MAY run ONE diagnostics
--     prompt during the same forge lifetime;
--   * within a cycle only the FIRST eligible run captures; later ones append a
--     skip note naming the first raw log (dedupe on the prompt's sha256);
--   * it NEVER fails its caller. A launch or capture problem is a recorded
--     `FINDING:` line, and every path exits 0, a Lua error included.
--
-- Usage: tillandsias-plan script run scripts/lua/forge-diagnostics-annex.lua [-- --reset | --status | --help]
--   (no flag)  run the annex, with dedup
--   --reset    clear the cycle marker (call once at cycle start)
--   --status   print the marker state
--
-- Files, under target/forge-diagnostics/:
--   diagnostics_<ts>.log         the agent's structured stdout report
--   diagnostics_<ts>.stderr.log  the container_launch event stream
--   current-prompt.sha256        the cycle marker: "<sha256> <raw log>"
--   cycle-skips.log              one line per dedup skip
--
-- The @env-profile / @env-inherit lines are load-bearing: the runner scrubs a
-- child's environment, and the launched forge needs the caller's podman, XDG
-- and display settings.
--
-- DIFFERENCE FROM THE .sh: the two logs are written when the launch ends, not
-- while it runs, so interrupting the annex leaves no partial log.

local NAME = "forge-diagnostics-annex"
local DIR = "target/forge-diagnostics"
local PROMPT = "plan/diagnostics/forge-diagnostics-prompt.txt"
local MARKER = DIR .. "/current-prompt.sha256"
local SKIPS = DIR .. "/cycle-skips.log"
local DISTILL = "scripts/lua/distill-forge-diagnostics.lua"
local CAPTURE_BYTES = 64 * 1024 * 1024

local function say(s) out.line("[forge-annex] " .. s) end
-- The runner's clock answers 20261216t055000z; the skip log is 2026-12-16T05:50:00Z.
local function now()
    return (time.iso_utc():gsub("^(%d%d%d%d)(%d%d)(%d%d)t(%d%d)(%d%d)(%d%d)z$", "%1-%2-%3T%4:%5:%6Z"))
end
local function read(p) return fs.exists(p) and fs.read(p) or "" end

-- "<sha> <log>" -> sha, log; an empty or absent marker is no marker.
local function marker()
    return text.trim(read(MARKER)):match("^(%S+)%s+(.+)$")
end

local function distill(raw)
    local plan = require("common.fixture").plan_binary()
    if not fs.exists(DISTILL) or not plan or plan == "" then
        say("FINDING: no runnable tillandsias-plan to distill with (non-blocking)")
        return
    end
    local r = proc.run{ argv = { plan, "script", "run", DISTILL, "--", "--latest", raw }, timeout_ms = 0 }
    for _, l in ipairs(text.lines(r.stdout or "")) do if l ~= "" then out.line(l) end end
    if not r.ok then
        log.raw(r.stderr or "")
        say("FINDING: distillation reported an issue (non-blocking)")
    end
end

local function annex()
    local prompt = read(PROMPT)
    if prompt == "" then
        say("FINDING: prompt file missing/empty (" .. PROMPT .. ") — annex skipped")
        return
    end
    local sha = hash.sha256(prompt)
    local seen, first = marker()
    if seen == sha then
        local note = now() .. " skip: prompt " .. sha:sub(1, 12) .. " already captured this cycle -> " .. first
        fs.write(SKIPS, read(SKIPS) .. note .. "\n")
        say("dedup skip — first raw log this cycle: " .. first)
        return
    elseif seen then
        say("prompt changed since last capture (" .. seen:sub(1, 12) .. " -> " .. sha:sub(1, 12) .. ") — re-capturing")
    end

    if not require("common.fixture").which("tillandsias") then
        say("FINDING: tillandsias not on PATH — cannot run forge diagnostics prompt; annex non-blocking, continuing")
        return
    end

    local stem = DIR .. "/diagnostics_" .. now():gsub("[-:]", "")
    local raw, err = stem .. ".log", stem .. ".stderr.log"
    say("capturing forge diagnostics -> " .. raw .. " (+ " .. err .. ")")
    -- The shell's $(cat file) dropped trailing newlines; keep the same argument.
    local r = proc.run{
        argv = { "tillandsias", ".", "--opencode", "--diagnostics", "--port", "19080", "--prompt", (prompt:gsub("\n+$", "")) },
        env = { TILLANDSIAS_NO_TRAY = "1" }, stdin = "", timeout_ms = 0, capture_bytes = CAPTURE_BYTES,
    }
    fs.write(raw, r.stdout or "")
    fs.write(err, r.stderr or "")
    if r.truncated then
        say("FINDING: diagnostics output exceeded " .. CAPTURE_BYTES .. " bytes and was cut — recorded, non-blocking")
    end
    if r.status ~= "exited" or r.code ~= 0 then
        say("FINDING: forge diagnostics prompt did not complete — recorded, non-blocking")
        return
    end
    if (r.stdout or "") == "" then
        say("FINDING: diagnostics capture produced empty output — recorded, non-blocking")
        return
    end
    fs.write(MARKER, sha .. " " .. raw .. "\n")
    say("captured + marked (" .. MARKER .. ")")
    if (r.stderr or "") == "" then
        say("FINDING: stderr capture is empty — no container_launch event stream observed; recorded, non-blocking")
    end
    distill(raw)
end

local flag = (arg or {})[1] or ""
local ok, why = pcall(function()
    fs.mkdir(DIR)
    if flag == "" then
        annex()
    elseif flag == "--reset" then
        fs.write(MARKER, "")
        say("cycle marker cleared (" .. MARKER .. ") — next annex run will capture")
    elseif flag == "--status" then
        local sha, first = marker()
        say(sha and ("marker present: " .. sha .. " " .. first) or "no marker — next annex run will capture")
    elseif flag == "-h" or flag == "--help" then
        say("usage: tillandsias-plan script run scripts/lua/forge-diagnostics-annex.lua [-- --reset | --status | --help]")
    else
        say("unknown flag: " .. flag .. " (see --help)")
    end
end)
if not ok then say("FINDING: the annex itself failed (" .. tostring(why) .. ") — non-blocking") end
verdict.ok(NAME, "non-blocking")
