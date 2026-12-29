#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:721-nyev, order:751-vega, order:1060-428m, order:1128-j9fc, order:2701-gr4c, spec:ci-release
-- @env PATH HOME PLAN_PROBE_ROOT PLAN_PROBE_ENTRY_SCAN LITMUS_SCAN_DIR
--
-- check-plan-binary-probe-usage.lua — every script that RUNS tillandsias-plan
-- resolves it through the shared probe (scripts/plan-binary-probe.sh), never
-- through a hardcoded target/ path. Ported from
-- scripts/check-plan-binary-probe-usage.sh (2701-gr4c); same rule, surfaces,
-- grammar and exit codes.
--
-- WHY A GATE: 704-zcgi centralised the probe, and four more hand-rolled
-- resolutions appeared anyway. An executable BIT is a claim; RUNNING the binary
-- is evidence (a WSL-built ELF beside a runnable .exe passes `[ -x ]`).
--
-- THE INVARIANT: a file that names a target/(release|debug)/tillandsias-plan
-- path in CODE (comments stripped; echo/printf/note/fail/say lines are output,
-- not execution) must SOURCE the probe (`.` or `source`) or call
-- resolve_plan_binary / mf_plan_binary. A bare filename is not use (1060-428m).
--
-- SURFACES, each named in the verdict so an unwalked surface is visible:
--   scripts  every *.sh under <scan dir> (default scripts)
--   entry    repo-root *.sh and scripts/gate-steps.d/*.step (1128-j9fc); only
--            when no scan dir is given, or PLAN_PROBE_ENTRY_SCAN=1
--   litmus   openspec/litmus-tests/*.yaml `command:` lines, PER COMMAND: the
--            compliant form there is mf_plan_binary, and only the
--            CHECKOUT-relative path is in scope (`$F/target/...` is a binary
--            the step built for itself)
-- images/default is still outside, deliberately: its MCP servers resolve the
-- path by EXECUTING it (plan_bin_runs), which a string test would red-gate.
--
-- GRAMMAR (exactly one verdict line on stdout):
--   ok:plan-binary-probe-usage:<eligible> eligible of <scanned> scanned [scripts=<e>/<s> litmus=<e>/<s> entry=<e>/<s>]   0
--   violation:plan-binary-probe-usage:<n>   (each file and the remedy on stderr)                                          1
--   could-not-run:plan-binary-probe-usage:<why>                                                                           2
--
-- Pattern tests are Lua over each file's text (no per-file spawn): the .sh's
-- per-file greps cost 6 s on yoga, past the preflight door's 5 s deadline
-- (1500-gu5r). One bulk `grep -l` still selects the candidates.

local PROBE_REL = "plan-binary-probe.sh"

local function abs_of(p)
    if p:sub(1, 1) == "/" or p:find("^%a:[/\\]") then return p end
    local here = text.trim(proc.run{ argv = { "pwd" }, timeout_ms = 5000 }.stdout or "")
    return (p == "." or p == "") and here or (here .. "/" .. p)
end
local ROOT = env.get("PLAN_PROBE_ROOT") or ""
ROOT = abs_of(ROOT ~= "" and ROOT or ".")
if proc.run{ argv = { "test", "-d", ROOT }, timeout_ms = 5000 }.code ~= 0 then
    verdict.emit("could-not-run:plan-binary-probe-usage:no-such-root:" .. ROOT, 2)
end
local SCAN_DIR = arg[1] or "scripts"
local ENTRY_SCAN = env.get("PLAN_PROBE_ENTRY_SCAN") or ""
if ENTRY_SCAN == "" then ENTRY_SCAN = arg[1] and "0" or "1" end
local LITMUS_DIR = env.get("LITMUS_SCAN_DIR") or ""
if LITMUS_DIR == "" then LITMUS_DIR = "openspec/litmus-tests" end

local function run(argv, stdin)
    local r = proc.run{ argv = argv, cwd = ROOT, stdin = stdin, timeout_ms = 300000 }
    return r.stdout or "", r.status == "exited" and r.code or -1
end
local function lines(s)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then out[#out + 1] = l end end
    return out
end
local function find_sorted(args)
    local o = run(args)
    local t = lines(o)
    for k, v in ipairs(t) do t[k] = v:gsub("^%./", "") end
    table.sort(t)
    return t
end
local function read(p)
    local o, c = run({ "cat", p })
    if c ~= 0 then return nil end
    return o
end

-- ── population ───────────────────────────────────────────────────────────────
local population = find_sorted({ "find", SCAN_DIR, "-name", "*.sh", "-type", "f" })
if ENTRY_SCAN == "1" then
    for _, f in ipairs(find_sorted({ "find", ".", "-maxdepth", "1", "-name", "*.sh", "-type", "f" })) do population[#population + 1] = f end
    for _, f in ipairs(find_sorted({ "find", "scripts/gate-steps.d", "-name", "*.step", "-type", "f" })) do population[#population + 1] = f end
end

-- One bulk grep names the only files the per-file work can count (1500-gu5r).
local function candidates(files, ere)
    local set = {}
    if #files == 0 then return set end
    local argv = { "grep", "-lE", ere, "/dev/null" }
    for _, f in ipairs(files) do argv[#argv + 1] = f end
    for _, f in ipairs(lines((run(argv)))) do set[f] = true end
    return set
end

-- target/(release|debug)/tillandsias-plan anywhere in s
local function names_path(s)
    return s:find("target/release/tillandsias%-plan") ~= nil or s:find("target/debug/tillandsias%-plan") ~= nil
end
-- The litmus form: (^|[^/$[:alnum:]_])\.?/?target/(release|debug)/tillandsias-plan,
-- i.e. the checkout-relative path, not one rooted at a variable.
local function names_checkout_path(s)
    for _, kind in ipairs({ "release", "debug" }) do
        local init = 1
        while true do
            local p = s:find("target/" .. kind .. "/tillandsias%-plan", init)
            if not p then break end
            -- the optional `\.?/?` before `target`, each combination
            for _, pre in ipairs({ "", "/", ".", "./" }) do
                local st = p - #pre
                if st >= 1 and s:sub(st, p - 1) == pre then
                    local before = st > 1 and s:sub(st - 1, st - 1) or ""
                    if before == "" or not before:match("[/$%w_]") then return true end
                end
            end
            init = p + 1
        end
    end
    return false
end
-- echo|printf|LANE_NOTES|note|fail|say followed by whitespace: an output line
local OUTPUT_WORDS = { "echo", "printf", "LANE_NOTES", "note", "fail", "say" }
local function is_output_line(l)
    for _, w in ipairs(OUTPUT_WORDS) do if l:find(w .. "%s") then return true end end
    return false
end
-- (^|[;&|[:space:]])(\.|source)[[:space:]]+[^;&|]*plan-binary-probe.sh  |  resolve_plan_binary  |  mf_plan_binary
local function uses_probe(code)
    if code:find("resolve_plan_binary", 1, true) or code:find("mf_plan_binary", 1, true) then return true end
    for _, l in ipairs(lines(code)) do
        for i = 1, #l do
            local prev = i > 1 and l:sub(i - 1, i - 1) or ""
            if prev == "" or prev:match("[;&|%s]") then
                local rest = l:sub(i)
                -- ERE `plan-binary-probe.sh`: the dot is any character
                if rest:match("^%.%s+[^;&|]*plan%-binary%-probe.sh") or rest:match("^source%s+[^;&|]*plan%-binary%-probe.sh") then
                    return true
                end
            end
        end
    end
    return false
end

local violations = {}
local checked, scanned, en_checked, en_scanned = 0, 0, 0, 0
local cand = candidates(population, "target/(release|debug)/tillandsias-plan")
for _, f in ipairs(population) do
    scanned = scanned + 1
    -- Classified by WHAT THE FILE IS, not where it sits (1128-j9fc).
    local surface = "scripts"
    if f:match("%.step$") or not f:find("/", 1, true) then surface = "entry"; en_scanned = en_scanned + 1 end
    if not f:match("/" .. PROBE_REL:gsub("%-", "%%-"):gsub("%.", "%%.") .. "$") and cand[f] then
        local raw = read(f) or ""
        local code_lines = {}
        for _, l in ipairs(lines(raw)) do code_lines[#code_lines + 1] = l:gsub("#.*", "") end
        local code = table.concat(code_lines, "\n")
        if names_path(code) then
            local kept = {}
            for _, l in ipairs(code_lines) do if not is_output_line(l) then kept[#kept + 1] = l end end
            if names_path(table.concat(kept, "\n")) then
                checked = checked + 1
                if surface == "entry" then en_checked = en_checked + 1 end
                -- Compliance on the SAME bytes eligibility was judged on (1060-428m).
                if not uses_probe(code) then violations[#violations + 1] = f end
            end
        end
    end
end
local sh_checked, sh_scanned = checked - en_checked, scanned - en_scanned

-- ── surface 2: litmus step commands (751-vega) ──────────────────────────────
local lit_checked, lit_scanned = 0, 0
if proc.run{ argv = { "test", "-d", ROOT .. "/" .. LITMUS_DIR }, timeout_ms = 5000 }.code == 0 then
    local yamls = find_sorted({ "find", LITMUS_DIR, "-name", "*.yaml", "-type", "f" })
    local lc = candidates(yamls, "target/(release|debug)/tillandsias-plan|mf_plan_binary")
    for _, f in ipairs(yamls) do
        lit_scanned = lit_scanned + 1
        if lc[f] then
            local cmds = {}
            for _, l in ipairs(lines(read(f) or "")) do
                if l:match("^%s*%-?%s*command:") then cmds[#cmds + 1] = l end
            end
            if #cmds > 0 then
                -- PER COMMAND, not per file (1060-428m, second correction).
                local hardcoded, bad_cmd = false, false
                for _, c in ipairs(cmds) do
                    if names_checkout_path(c) then
                        hardcoded = true
                        if not c:find("mf_plan_binary", 1, true) then bad_cmd = true end
                    end
                end
                local compliant = false
                if not hardcoded then
                    compliant = table.concat(cmds, "\n"):find("mf_plan_binary", 1, true) ~= nil
                elseif not bad_cmd then
                    compliant = true
                end
                if hardcoded or compliant then
                    lit_checked = lit_checked + 1
                    if not compliant then violations[#violations + 1] = f end
                end
            end
        end
    end
end
checked, scanned = checked + lit_checked, scanned + lit_scanned

if #violations > 0 then
    for _, v in ipairs(violations) do
        io.stderr:write("  " .. v .. " runs tillandsias-plan from a hardcoded target/ path without sourcing scripts/" .. PROBE_REL .. "\n")
    end
    io.stderr:write('  REMEDY (scripts): . "$(dirname "${BASH_SOURCE[0]}")/plan-binary-probe.sh"; PLAN="$(resolve_plan_binary)"\n')
    io.stderr:write("  REMEDY (litmus):  MFPLAN=\"$(mf_plan_binary)\" || { echo 'FAIL: no runnable tillandsias-plan'; exit 1; }\n")
    io.stderr:write("  An executable bit is a claim; running the binary is evidence (704-zcgi, 721-nyev, 751-vega).\n")
    verdict.emit("violation:plan-binary-probe-usage:" .. #violations, 1)
end
verdict.emit(string.format("ok:plan-binary-probe-usage:%d eligible of %d scanned [scripts=%d/%d litmus=%d/%d entry=%d/%d]",
    checked, scanned, sh_checked, sh_scanned, lit_checked, lit_scanned, en_checked, en_scanned), 0)
