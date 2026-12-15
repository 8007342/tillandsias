#!/usr/bin/env -S tillandsias-plan script run
-- preflight: gate-only — runs scripts/lua/test-tool-materialize.lua several times (nested toolbox arms); 29 s uncapped on yoga 2026-09-29
-- @env PATH HOME TMPDIR USER LANG XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS TILLANDSIAS_HOST_KIND
-- @trace order:1269-gfdi, spec:ci-release, order:1300-q7eq, order:2185-tmls, order:2626-yzqe
--
-- test-tool-materialize-litmus-surfaces-arm.lua — PORTED from the .sh of the
-- same name; same arms (0, 1, 1b, 2, 3, 4), same skips, same verdict grammar.
--
-- THE DEFECT. litmus:tool-materialization's arms step ended in `| tail -1`, so
-- a red printed exactly one line — `tool-materialize: FAIL` — naming no arm, no
-- measurement and no regime (measured on macuahuitl 2026-09-19 at 720e148bc).
--
-- WHAT THIS PINS. Not "the fixture passes": that a RED IS READABLE, and that a
-- ratio measured in a bad regime reports a named skip instead of a bare red.
-- The subject honours TILLANDSIAS_TOOL_MATERIALIZE_FORCE_MARGIN_FAIL (fails the
-- MEASUREMENT only) and _LOADAVG / _AVAIL_KB (inject the probe's INPUTS); the
-- skip-vs-red branch is production's. ARM 0 requires the probe to read the REAL
-- host values with nothing injected.
--
-- PORT NOTES.
--   ARM 1 runs the litmus step's own command. The .sh used `bash -c`, which the
--   door refuses (1252-fg9e); the same command goes to `bash -s` on stdin, the
--   kit's own route (fixture.plan_binary), so it is still that string, run by
--   bash, cwd = the checkout.
--   The subject drives a nested `toolbox run`, so its children get the session
--   variables toolbox needs (XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS); the
--   door's allowlist would otherwise strip them and ARM 0 would measure that.
--
-- Usage:   tillandsias-plan script run scripts/lua/test-tool-materialize-litmus-surfaces-arm.lua
-- Verdict: ok:tool-materialize-litmus:arm-surfaced:<p>/<n>[ (<k> skipped: <reasons>)]
--          blocked:tool-materialize-litmus:arm-surfaced:<f>-failed-of-<n>

local fixture = require "common.fixture"
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local LIT = "lit" .. "mus"
local SUBJECT = "scripts/lua/test-tool-materialize.lua"  -- the .sh retired in 2795-yr68
local PLAN = fixture.plan_binary()
local STEP_FILE = "openspec/" .. LIT .. "-tests/" .. LIT .. "-tool-materialization.yaml"

local pass, fail, skipped, reasons = 0, 0, 0, {}
local function ok(s) out.line("ok:   " .. s); pass = pass + 1 end
local function bad(s) out.line("FAIL: " .. s); fail = fail + 1 end
-- A NAMED SKIP IS NOT A PASS AND NOT A FAILURE (1300-q7eq); the SHORT reason
-- travels with the verdict, collapsed when repeated.
local function skiparm(line, short)
    out.line("skip: " .. line); skipped = skipped + 1
    for _, r in ipairs(reasons) do if r == short then return end end
    reasons[#reasons + 1] = short
end

local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local BASE_ENV = {}
for _, k in ipairs{ "PATH", "HOME", "TMPDIR", "USER", "LANG", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS" } do
    BASE_ENV[k] = envs(k)
end
local function with(extra)
    local e = {}
    for k, v in pairs(BASE_ENV) do e[k] = v end
    for k, v in pairs(extra or {}) do e[k] = v end
    return e
end
local function sh(argv, extra, stdin)
    local r = proc.run{ argv = argv, cwd = ROOT, env = with(extra), stdin = stdin, timeout_ms = 900000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function cmd(argv) local r = proc.run{ argv = argv, timeout_ms = 10000 }; return r.code, r.stdout or "" end
local function lines(s) local t = {}; for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end; return t end
local function first_match(s, pat) for _, l in ipairs(lines(s)) do local m = l:match(pat); if m then return m end end end

-- ---------------------------------------------------------------- ARM 0
local no_toolbox, no_toolbox_tag = false, "toolbox arms skipped"
local rc0, real = sh({ PLAN, "script", "run", SUBJECT })
local subj_skip = first_match(real, "(arms 4%-7 need [^\"]*)")
if rc0 ~= 0 then
    bad("ARM 0: the subject fixture is RED on this host with nothing injected — every arm below would be measuring a broken baseline: " .. real:sub(-400))
elseif subj_skip then
    -- THE DISCRIMINATOR IS CONTAINER-NESS, NOT uname (1300-q7eq v3): bare-metal
    -- Linux without a working builder is an anomaly; a forge, a toolbox, a WSL
    -- build distro and a Mac keep the named skip.
    local _, uname = cmd{ "uname", "-s" }
    local _, osrel = cmd{ "cat", "/proc/sys/kernel/osrelease" }
    local bare_linux = text.trim(uname) == "Linux"
        and cmd{ "test", "-e", "/run/.containerenv" } ~= 0 and cmd{ "test", "-e", "/.dockerenv" } ~= 0
        and not osrel:lower():find("microsoft", 1, true)
        and envs("TILLANDSIAS_HOST_KIND") ~= "forge"
    if bare_linux then
        bad("ARM 0: on BARE-METAL LINUX the subject skipped its toolbox arms (" .. subj_skip .. ") — an anomaly, not a platform fact: this host is expected to have a working tillandsias-builder carrying jq, and without it step 414 would go green while guarding nothing")
    else
        no_toolbox = true
        if subj_skip:find("carry jq", 1, true) then no_toolbox_tag = "builder present but its jq is not usable"
        elseif subj_skip:find("need a toolbox", 1, true) then no_toolbox_tag = "no toolbox" end
        ok("ARM 0: the subject SKIPPED arms 4-7 (" .. subj_skip .. "), so the regime probe could not run — arms 1, 1b and 2 are skipped by name below for the same reason, so NOTHING in this run exercises the margin arm; that coverage lives on a host with a working builder")
    end
elseif real:find("skip:tool-materialize-margin:loaded-host", 1, true) then
    local m = first_match(real, "(skip:tool%-materialize%-margin:loaded%-host:%S*)") or "loaded-host"
    ok("ARM 0: the subject SKIPPED the margin arm under load with its own regime line (" .. m .. "), which is what a quiet host reports as such; coverage of this regime lives in ARM 2")
elseif real:find("skip:tool-materialize-margin:no-regime-probe", 1, true) then
    ok("ARM 0: the host has no readable regime probe source and the margin arm NAMED that absence (skip:tool-materialize-margin:no-regime-probe) rather than redding")
else
    local m = real:match("regime quiet %((load %d+%.%d+ on %d+ cpus, %d+kB free)%)")
    if m then
        ok("ARM 0: the regime probe read REAL host values with nothing injected (" .. m .. ")")
    else
        bad("ARM 0: the margin arm did not report a measured regime from the real host — the probe's production reading path is not exercised by arms 1-2, which inject their inputs")
    end
end

-- ARMS 1, 1b, 2 inject into the subject's margin arm (its ARM 7), which needs a
-- toolbox; without one they are skipped BY NAME (965-sxec).
if no_toolbox then
    local why = no_toolbox_tag .. ", margin arm not exercised"
    skiparm("ARM 1: needs a toolbox — the subject skips its margin arm on this host, so a forced failure never reaches it", why)
    skiparm("ARM 1b: needs a toolbox — same reason as ARM 1", why)
    skiparm("ARM 2: needs a toolbox — an injected load cannot reach a margin arm that does not run", why)
else
    -- ------------------------------------------------------------ ARM 1
    -- THE STEP'S OWN COMMAND (2185-tmls), read from the YAML, run by bash with
    -- cwd = the checkout, regime forced QUIET so a genuine red stays a red.
    local arms_cmd
    for _, l in ipairs(lines(fs.read(STEP_FILE) or "")) do
        local c = l:match('^%s*command: "(.*script run scripts/lua/test%-tool%-materialize%.lua[^"]*)"$')
        -- YAML double-quoted: the step carries \" for a quote, and bash must see the unescaped form.
        if c then arms_cmd = c:gsub('\\"', '"'):gsub("\\\\", "\\"); break end
    end
    local step_rc, step_out
    if not arms_cmd then
        step_rc, step_out = 0, "no step in " .. STEP_FILE .. " runs " .. SUBJECT
    else
        step_rc, step_out = sh({ SH, "-s" }, {
            TILLANDSIAS_TOOL_MATERIALIZE_FORCE_MARGIN_FAIL = "1",
            TILLANDSIAS_TOOL_MATERIALIZE_LOADAVG = "0.01",
            TILLANDSIAS_TOOL_MATERIALIZE_AVAIL_KB = "99999999" }, arms_cmd .. "\n")
    end
    local has = function(s) return step_out:find(s, 1, true) ~= nil end
    if step_rc == 0 then
        bad("ARM 1: the litmus step PASSED while an arm was forced to fail — the step is not adjudicating on the fixture's verdict at all")
    elseif has("ARM 7") and has("tool-materialize: FAIL") then
        ok("ARM 1: the red NAMES the failing arm and keeps the summary verdict (pre-fix: only 'tool-materialize: FAIL' survived the tail)")
    elseif has("tool-materialize: FAIL") then
        bad("ARM 1: the captured output has the summary verdict but NOT the failing arm — this is the pre-fix behaviour, the reason is still being discarded")
    else
        bad("ARM 1: the captured output names neither the arm nor the verdict: " .. step_out:sub(-400))
    end
    if step_out:find("bought less than 4x over per%-call dispatch %(%d+ms vs %d+ms") then
        ok("ARM 1b: the red carries its measurement and states the regime probe found the host quiet, so load is excluded in the output itself")
    else
        bad("ARM 1b: the red names an arm but not its numbers — a reader still cannot tell a broken mechanism from a slow host")
    end

    -- ------------------------------------------------------------ ARM 2
    local skip_rc, skip_out = sh({ PLAN, "script", "run", SUBJECT }, {
        TILLANDSIAS_TOOL_MATERIALIZE_FORCE_MARGIN_FAIL = "1", TILLANDSIAS_TOOL_MATERIALIZE_LOADAVG = "99.0" })
    if skip_rc ~= 0 then
        bad("ARM 2: a ratio that failed under a loaded host produced a RED (rc=" .. skip_rc .. ") — the regime guard did not fire: " .. skip_out:sub(-400))
    elseif skip_out:find("skip:tool%-materialize%-margin:loaded%-host:load=99%.0:cpus=%d+ %(%d+ms vs %d+ms")
        and skip_out:find("ok:tool-materialize:all", 1, true) then
        ok("ARM 2: a loaded host yields skip:tool-materialize-margin:<regime> WITH its numbers, and the run still ends in its verdict token")
    elseif skip_out:find("skip:tool-materialize-margin", 1, true) then
        bad("ARM 2: the skip is named but is missing its regime detail or its measurements, or the verdict token did not survive it")
    else
        bad("ARM 2: no named skip under a loaded host: " .. skip_out:sub(-400))
    end
end

-- ---------------------------------------------------------------- ARM 3
-- On the `command:` lines ONLY: the comment above the step names the removed
-- idiom, and a whole-file grep would find its own documentation.
local truncates = false
for _, l in ipairs(lines(fs.read(STEP_FILE) or "")) do
    if l:match("^%s*command:") and l:find("tail -1", 1, true) then truncates = true end
end
if truncates then
    bad("ARM 3: a step's command pipes through 'tail -1' again — a red will print one contentless line")
else
    ok("ARM 3: no step command in " .. STEP_FILE .. " truncates its output (the comment above the step may name the idiom; commands may not use it)")
end

-- ---------------------------------------------------------------- ARM 4
-- THE LOCALE PIN ON THE BSD LOAD READ, toolbox-independent (1300-q7eq,
-- 2626-yzqe). Probe the SUBJECT first (vm.loadavg is a BSD/macOS key; glibc
-- reads /proc/loadavg), then CHOOSE a locale verified comma-decimal by
-- `locale decimal_point`, de_DE first (fr_CH is dot-decimal on glibc).
local SYSCTL = fixture.which("sysctl", BASE_ENV.PATH)
local function loadavg(lc)
    local r = proc.run{ argv = { SYSCTL, "-n", "vm.loadavg" }, env = with{ LC_ALL = lc }, timeout_ms = 10000 }
    return r.code, r.stdout or ""
end
local function second_field(s) local i = 0; for w in s:gmatch("%S+") do i = i + 1; if i == 2 then return w end end; return "" end
local function pick_locale()
    local _, all = cmd{ "locale", "-a" }
    local tried = ""
    for _, c in ipairs{ "de_DE", "fr_FR", "fr_CH" } do
        local name
        for _, l in ipairs(lines(all)) do
            local low = l:lower()
            if low == c:lower() .. ".utf-8" or low == c:lower() .. ".utf8" then name = l; break end
        end
        if not name then
            tried = tried .. " " .. c .. ":not-installed"
        else
            local r = proc.run{ argv = { "locale", "decimal_point" }, env = with{ LC_ALL = name }, timeout_ms = 10000 }
            local dp = text.trim(r.stdout or "")
            if dp == "," then return name, tried end
            tried = tried .. " " .. name .. ":decimal_point='" .. dp .. "'"
        end
    end
    return nil, tried
end
local probe_rc, probe = 1, ""
if SYSCTL then probe_rc, probe = loadavg("C") end
if not SYSCTL then
    skiparm("ARM 4: no sysctl on this host, so the BSD load read cannot be exercised", "no sysctl")
elseif probe_rc ~= 0 or text.trim(probe) == "" then
    skiparm("ARM 4: this host has no vm.loadavg sysctl (a BSD/macOS key; glibc Linux reads /proc/loadavg), so the subject's BSD load read does not exist here", "no vm.loadavg (not BSD)")
else
    local loc, tried = pick_locale()
    if not loc then
        skiparm("ARM 4: no installed locale verified comma-decimal; tried:" .. tried, "no verified comma-decimal locale")
    else
        local _, rawo = loadavg(loc)
        local raw, pin = second_field(rawo), second_field(probe)
        if raw:find(",", 1, true) then
            if pin:match("%..*%d$") then
                ok("ARM 4: the comma locale DOES reform the load (" .. raw .. ") and LC_ALL=C pins it to the dotted form (" .. pin .. ") that ARM 0's regex requires")
            else
                bad("ARM 4: LC_ALL=C did not yield a dotted decimal (got '" .. pin .. "') — ARM 0's regex would not match it")
            end
        else
            skiparm("ARM 4: this host does not produce a comma decimal under " .. loc .. " (got '" .. raw .. "'), so the pin cannot be demonstrated here", "comma form not inducible")
        end
    end
end

out.line("")
local total = pass + fail
if fail == 0 then
    if skipped > 0 then
        verdict.emit(string.format("ok:tool-materialize-%s:arm-surfaced:%d/%d (%d skipped: %s)", LIT, pass, total, skipped, table.concat(reasons, ", ")), 0)
    end
    verdict.emit(string.format("ok:tool-materialize-%s:arm-surfaced:%d/%d", LIT, pass, total), 0)
end
verdict.emit(string.format("blocked:tool-materialize-%s:arm-surfaced:%d-failed-of-%d", LIT, fail, total), 1)
