#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:989-ykks, order:2855-d4w3
-- @env PATH
-- @env HOME
-- @env CARGO_HOME
-- @env TILLANDSIAS_HOST_KIND
-- @env TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-host-tools.lua — the fixture for scripts/check-host-tools.sh, ported
-- from scripts/test-host-tools.sh (2855-d4w3) with the same arms, in the same
-- order, under the same names. The subject and the .sh provers stay shell.
--
-- THE PACKET'S SECOND CRITERION is that this be verified on a host that is
-- ACTUALLY MISSING SOMETHING, "not only on a host where everything is present —
-- the whole defect is that a complete host cannot detect this". A complete host
-- can only satisfy that by CONSTRUCTING absence, and doing so soundly is
-- harder than it looks:
--
--   * A non-executable shim in a PATH prefix DOES NOT HIDE ANYTHING. `command -v`
--     skips the non-executable entry and finds the real binary further along
--     PATH. Measured 2026-09-03 — a first attempt used shims, reported "jq is
--     not required", and was proving nothing while looking like a measurement.
--   * Removing a PATH DIRECTORY removes unrelated siblings. Dropping
--     /opt/homebrew/bin to hide `timeout` also hides `gh`, and the resulting
--     failure cannot be attributed.
--
-- So isolation is a SYMLINK FARM: a directory holding exactly the tools that
-- should be present, used as the entire PATH. One variable moves at a time.
-- Every tool is resolved against THIS process's PATH before any farm exists,
-- and the subject runs under an absolute bash, so a farm never hides the
-- interpreter that runs it.
--
-- The rationale of each arm (1004-x9ua, 1004-cp6p, 1123-99jc, 2268-kvxh) is
-- kept beside it below, shortened; the git history of the .sh has the long
-- form and the measurements that motivated each one.
--
-- USAGE   tillandsias-plan script run scripts/lua/test-host-tools.lua
-- GRAMMAR ok:host-tools:<n> arms (exit 0) | violation:host-tools:<n>-failed (exit 1)

local fixture = require "common.fixture"
local T = fixture.new("host-tools")

local ROOT = fixture.repo_root()
local CHECK = ROOT .. "/scripts/check-host-tools.sh"
if not fs.exists("scripts/check-host-tools.sh") then T:refuse("no-check:" .. CHECK) end
local SPEC_SRC = fs.read("scripts/host-tools-spec.txt") or T:refuse("no-spec:scripts/host-tools-spec.txt")

local BASH = fixture.which("bash") or T:refuse("no-bash-on-PATH")

local function run(argv, e)
    return proc.run{ argv = argv, cwd = ROOT, env = e, timeout_ms = 300000 }
end
local UNAME = text.trim(run{ "uname", "-s" }.stdout or "")
local MSYS = UNAME:match("^MINGW") or UNAME:match("^MSYS") or UNAME:match("^CYGWIN")
local PLAT = (UNAME == "Darwin") and "macos" or (MSYS and "windows" or UNAME:lower())

-- TWO SPELLINGS OF EVERY PATH ON MSYS (doris-windows, 2026-12-13). The runner
-- is a native exe: its PATH is C:\...;... and its scratch is C:/..., which a
-- bash PATH or a ':'-joined prefix list cannot hold (C: splits at the colon).
-- The first msys run of this port read PATH natively, resolved nothing, built
-- an empty farm, and the subject died on `dirname: command not found` with
-- rc 0 (4 red arms). So: what a SHELL child reads (PATH, the prefix list)
-- takes the POSIX spelling, from bash itself; what a NATIVE child reads (the
-- plan runner) keeps the native one. Off MSYS both spellings are identical.
local NATIVE_PATH = env.get("PATH") or "/usr/bin:/bin"
local function P(abs) -- the POSIX spelling of an absolute path, for a shell child
    if not MSYS then return abs end
    local r = run{ "cygpath", "-u", abs }
    return (r.code == 0 and text.trim(r.stdout or "") ~= "") and text.trim(r.stdout) or abs
end
local SH_PATH = NATIVE_PATH -- the PATH a shell child gets, in its own spelling
if MSYS then
    local r = proc.run{ argv = { "cygpath", "-u", "-p", NATIVE_PATH }, timeout_ms = 10000 }
    if r.code ~= 0 or text.trim(r.stdout or "") == "" then T:refuse("cygpath-p-failed:" .. tostring(r.stderr)) end
    SH_PATH = text.trim(r.stdout)
end

-- The spec rows: tool|kind|scope|platforms|prover|expect|why|remedy (2717-7v6d).
local SPEC = {}
for line in (SPEC_SRC .. "\n"):gmatch("([^\n]*)\n") do
    if not line:match("^%s*#") and not line:match("^%s*$") then
        local f = {}
        for v in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = v end
        SPEC[#SPEC + 1] = { tool = f[1], kind = f[2], scope = f[3], platforms = f[4], prover = f[5], expect = f[6] }
    end
end
local function on(platforms, p) return ("," .. platforms .. ","):find("," .. p .. ",", 1, true) ~= nil end

-- A prover is a bash script under scripts/ or a Lua decider under scripts/lua/,
-- run on the plan binary by ABSOLUTE path (the farm does not carry it).
local PLAN_BIN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if not PLAN_BIN or PLAN_BIN == "" then PLAN_BIN = fixture.plan_binary() end
-- Usable means absolute and it ANSWERS, never fs.exists: fs.* is confined to
-- the repo, and a runner from another checkout (TILLANDSIAS_SCRIPT_RUNNER_BIN)
-- sits outside it. On msys that refusal aborted the run (doris-windows).
local RUNNER_OK = PLAN_BIN ~= "" and fixture.is_abs(PLAN_BIN)
    and select(2, pcall(function() return proc.run{ argv = { PLAN_BIN, "--version" }, timeout_ms = 30000 }.code == 0 end)) == true
local W = T:scratch()
local function last_line(s)
    local last = ""
    for l in (s or ""):gmatch("[^\n]+") do last = l end
    return last
end
-- dir: a farm dir under scratch (nil = the host's PATH). A Lua prover runs on
-- the native runner, so it gets the native spelling; a .sh gets the POSIX one.
local function run_prover(prover, dir)
    local r
    if prover:match("%.lua$") then
        r = run({ PLAN_BIN, "script", "run", ROOT .. "/scripts/" .. prover },
            { PATH = dir and (W.abs .. "/" .. dir) or NATIVE_PATH, TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN_BIN })
    else
        r = run({ BASH, ROOT .. "/scripts/" .. prover }, { PATH = dir and P(W.abs .. "/" .. dir) or SH_PATH })
    end
    return last_line(r.stdout)
end

local function mkdir(d) run{ "mkdir", "-p", W.abs .. "/" .. d } end
local function rmrf(d) run{ "rm", "-rf", W.abs .. "/" .. d } end
local function write_exec(rel, body)
    fs.write(W.rel .. "/" .. rel, body)
    run{ "chmod", "+x", W.abs .. "/" .. rel }
end

-- Put tool src in a farm as dst. A symlink, except under MSYS: there `ln -s`
-- COPIES, and a copied .exe cannot load its DLLs from a narrow PATH (rc 127,
-- no output), so it is an exec wrapper instead (2268-kvxh).
local function link_tool(src, dst_rel)
    if MSYS then
        write_exec(dst_rel, string.format('#!/bin/sh\nexec "%s" "$@"\n', src))
    else
        run{ "ln", "-sf", src, W.abs .. "/" .. dst_rel }
    end
end

local FARM_TOOLS = { "git", "jq", "cargo", "rustc", "rustup", "gh", "timeout", "gtimeout", "pkg-config", "curl", "shasum",
    "sha256sum", "plutil", "codesign", "xcrun", "podman", "python3", "ruby", "awk", "sed", "grep", "tar", "gzip", "xz",
    "find", "sort", "head", "tail", "wc", "basename", "dirname", "mktemp", "chmod", "cp", "mv", "rm", "ln", "ls", "cat",
    "printf", "date", "hostname", "uname", "id", "stat", "openssl", "ssh-keygen", "nc", "pgrep", "lsof", "file", "diff",
    "comm", "tr", "cut", "env", "bash", "sh" }
local RESOLVED = {} -- tool -> path on this process's PATH, or false
local function host_has(t)
    -- No path argument: bash searches its OWN PATH, which is POSIX on msys.
    if RESOLVED[t] == nil then RESOLVED[t] = fixture.which(t) or false end
    return RESOLVED[t] or nil
end
-- Build a farm of everything the checks might reach, minus the named tools.
local function farm(dir, skip)
    rmrf(dir); mkdir(dir)
    local hide = {}
    for _, s in ipairs(skip or {}) do hide[s] = true end
    for _, t in ipairs(FARM_TOOLS) do
        local p = not hide[t] and host_has(t)
        if p then link_tool(p, dir .. "/" .. t) end
    end
    return P(W.abs .. "/" .. dir)
end
local function in_farm(t, dir) return fixture.which(t, dir) ~= nil end
local function check(argv_tail, e)
    local argv = { BASH, CHECK }
    for _, a in ipairs(argv_tail or {}) do argv[#argv + 1] = a end
    local r = run(argv, e or { PATH = SH_PATH })
    return { rc = r.code, out = text.trim(r.stdout or ""), all = (r.stdout or "") .. (r.stderr or "") }
end
local function got(x) return "rc=" .. tostring(x.rc) .. " out=[" .. x.out .. "]" end
local function has(s, lit) return (s or ""):find(lit, 1, true) ~= nil end

-- 1. This host, as it is. Whatever the answer, it must be well-formed.
local live = check()
local function well_formed(v)
    local tail = v:match("^ok:host%-tools:%l+:gate:%d+ present; tray%-build:%d+ present(.*)$")
    if tail then return tail == "" or tail:match("^, missing [%l%d,._%-]+$") ~= nil end
    return v:match("^missing:host%-tools:%l+:gate:[%l%d,._%-]+$") ~= nil
end
T:arm("live verdict is well-formed: " .. live.out, well_formed(live.out), got(live))

-- 2. CONSTRUCTED ABSENCE — the criterion. Hide a tool the CURRENT platform
--    requires and assert the CURRENT platform's verdict (timeout is required on
--    macos only; on linux hiding it correctly changes nothing). The check also
--    resolves through standard absolute prefixes (1004-x9ua), so those are
--    pointed at an empty dir, or the check reaches straight past the farm.
local absent_tool, absent_extra = "cargo", "cargo"
if UNAME == "Darwin" then absent_tool, absent_extra = "timeout", "gtimeout" end
local F1 = farm("farm", { absent_tool, absent_extra })
mkdir("noprefix"); mkdir("empty")
local NOPREFIX, EMPTY = P(W.abs .. "/noprefix"), P(W.abs .. "/empty")
local x = check({}, { PATH = F1, TILLANDSIAS_HOST_TOOL_PREFIXES = NOPREFIX })
T:arm(string.format("a genuinely absent required tool is named, exit 1 (%s/%s)", PLAT, absent_tool),
    x.rc == 1 and x.out:match("^missing:host%-tools:" .. PLAT .. ":") ~= nil and has(x.out, absent_tool), got(x))

-- 3. NEGATIVE CONTROL FOR THE ISOLATION ITSELF: if the farm did not hide the
--    tool, arm 2 would pass for the wrong reason (what the shim approach did).
T:arm("the farm actually hides the tool, so arm 2 means what it says", not in_farm(absent_tool, F1), "found " .. absent_tool .. " in the farm")

-- 4. EVERY CLAIM WITH A PROVER IS FALSIFIED: an entry that is not actually
--    required fails HERE. The control run (1004-x9ua) asks the prover with the
--    tool PRESENT first: when the tool makes no difference the prover never
--    reached the dependency, and that is a named SKIP, counted, never a pass
--    about the tool (measured on macneo-macos 2026-09-04: a rotted gh token
--    made the timeout row read as a coreutils fault).
local unverified = 0
for _, row in ipairs(SPEC) do
    if row.tool ~= "" and on(row.platforms, PLAT) then
        if row.prover == "-" then
            unverified = unverified + 1
        else
            local ready = true
            if row.prover:match("%.lua$") then
                if not fs.exists("scripts/" .. row.prover) then
                    T:arm("prover for " .. row.tool .. " exists: " .. row.prover, false, "missing"); ready = false
                elseif not RUNNER_OK then
                    -- No runner is a FAIL, not a skip: both runs would print nothing, agree, and read as a precondition.
                    T:arm("a script runner resolves for the Lua prover " .. row.prover, false,
                        "remedy: cargo build --release -p tillandsias-plan, or set TILLANDSIAS_SCRIPT_RUNNER_BIN"); ready = false
                end
            elseif not fs.exists("scripts/" .. row.prover) then
                T:arm("prover for " .. row.tool .. " exists: " .. row.prover, false, "missing"); ready = false
            end
            if ready then
                local ctl = run_prover(row.prover, nil)
                -- coreutils ships both names; hiding one leaves the fallback in place.
                farm("f2", row.tool == "timeout" and { "timeout", "gtimeout" } or { row.tool })
                local g = run_prover(row.prover, "f2")
                if g:sub(1, #row.expect) == row.expect then
                    T:arm("without " .. row.tool .. ", " .. row.prover .. " reports " .. row.expect, true, g)
                elseif g == ctl then
                    unverified = unverified + 1
                    T:arm("SKIP " .. row.tool .. "/" .. row.prover .. ": precondition does not hold here — the verdict is identical with and without the tool, so the prover never reached the dependency (both=[" .. g .. "])", true, g)
                else
                    T:arm("without " .. row.tool .. ", " .. row.prover .. " reports " .. row.expect, false,
                        "got=[" .. g .. "] with-tool=[" .. ctl .. "]")
                end
            end
        end
    end
end

-- 4b. THE NARROWING IS PROVED ON BOTH SIDES (1004-x9ua): the check once read
--     the OPERATOR'S PATH as the HOST'S inventory. Both arms drive the prefixes
--     through TILLANDSIAS_HOST_TOOL_PREFIXES. platforms is field 4 (1004-cp6p).
local reqs = {}
for _, row in ipairs(SPEC) do
    if row.tool ~= "" and row.scope == "gate" and on(row.platforms, PLAT) then reqs[#reqs + 1] = row.tool end
end
mkdir("offpath")
local have_all = true
for _, t in ipairs(reqs) do
    local p = host_has(t)
    if p then link_tool(p, "offpath/" .. t) else have_all = false end
end
local OFFPATH = P(W.abs .. "/offpath")
if have_all then
    local BARE = farm("bare", reqs)
    x = check({}, { PATH = BARE, TILLANDSIAS_HOST_TOOL_PREFIXES = OFFPATH })
    T:arm("1004-x9ua: tools present in a standard prefix but off PATH resolve, not MISSING",
        x.rc == 0 and x.out:match("^ok:host%-tools:") ~= nil, got(x))
    local leaked = {}
    for _, t in ipairs(reqs) do if in_farm(t, BARE) then leaked[#leaked + 1] = t end end
    T:arm("1004-x9ua: the bare farm really hides every required tool, so the arm above means what it says",
        #leaked == 0, "leaked=[" .. table.concat(leaked, ",") .. "]")
    x = check({}, { PATH = BARE, TILLANDSIAS_HOST_TOOL_PREFIXES = EMPTY })
    T:arm("1004-x9ua: a tool absent from PATH and every prefix still fails, exit 1",
        x.rc == 1 and x.out:match("^missing:host%-tools:" .. PLAT .. ":") ~= nil, got(x))
    -- CRITERION 2 is about the LIVE host: no verdict may name an installed tool.
    local liars = {}
    for _, t in ipairs(reqs) do
        if host_has(t) then
            for pos in live.out:gmatch("()[:,]" .. t:gsub("%p", "%%%0")) do
                local after = live.out:sub(pos + 1 + #t, pos + 1 + #t)
                if after == "" or after == "," then liars[#liars + 1] = t; break end
            end
        end
    end
    T:arm("1004-x9ua: no verdict names a tool that is installed on this host (criterion 2)", #liars == 0,
        "named=[" .. table.concat(liars, ",") .. "] verdict=[" .. live.out .. "]")
else
    T:arm("1004-x9ua: skipped both-sides arms — this host genuinely lacks a required tool, so the positive side cannot be constructed", true, "")
end

-- 4c. The timeout alternate is read off the CONSUMER (1004-x9ua):
--     check-credential-channel.sh accepts timeout OR gtimeout.
if PLAT == "macos" and host_has("gtimeout") then
    rmrf("gt"); mkdir("gt")
    link_tool(host_has("gtimeout"), "gt/gtimeout")
    for _, t in ipairs(reqs) do
        if t ~= "timeout" and host_has(t) then link_tool(host_has(t), "gt/" .. t) end
    end
    local skip = {}
    for _, t in ipairs(reqs) do skip[#skip + 1] = t end
    skip[#skip + 1] = "gtimeout"
    x = check({}, { PATH = farm("bare2", skip), TILLANDSIAS_HOST_TOOL_PREFIXES = P(W.abs .. "/gt") })
    T:arm("1004-x9ua: gtimeout alone satisfies the timeout requirement, as its consumer does", x.rc == 0, got(x))
end

-- ── 1004-cp6p: SCOPE AND KIND ──────────────────────────────────────────────
-- 5a. A host missing only tray-build tools must not fail: widening what is
--     DESCRIBED must never widen what is ENFORCED on the gate.
x = check({}, { PATH = farm("notray", { "zig", "cargo-zigbuild" }), TILLANDSIAS_HOST_TOOL_PREFIXES = NOPREFIX })
T:arm("1004-cp6p: a tray-build-only shortfall does not fail the gate", x.rc == 0 and x.out:match("^ok:host%-tools:") ~= nil, got(x))
-- 5b. And it must still be NAMED.
T:arm("1004-cp6p: the verdict names the tray-build scope it covered", has(x.out, "tray-build:"), got(x))

-- 5c. A gate-scope tool keeps its terminal force (the negative half of 5a).
x = check({}, { PATH = farm("nogate", { "cargo", "rustc" }), TILLANDSIAS_HOST_TOOL_PREFIXES = NOPREFIX })
T:arm("1004-cp6p: a missing gate-scope tool still fails, exit 1",
    x.rc == 1 and x.out:match("^missing:host%-tools:%l*:gate:") ~= nil, got(x))

-- 5d. A rustup target is not a binary. A stub rustup reports ONE installed
--     target. Both rustup-target rows are declared macos, so the arm asserts
--     the right thing on EACH platform: named where in scope, ABSENT where not
--     (green on macOS and red on Linux was the first version of this arm).
mkdir("rustupstub")
write_exec("rustupstub/rustup", "#!/bin/sh\n# stub: reports ONE installed target, so the other declared triple is missing\n"
    .. '[ "$1" = target ] && { echo aarch64-unknown-linux-musl; exit 0; }\nexit 0\n')
x = check({}, { PATH = P(W.abs .. "/rustupstub") .. ":" .. SH_PATH })
if PLAT == "macos" then
    T:arm("1004-cp6p: a missing rustup target is reported, naming the triple", has(x.all, "x86_64-unknown-linux-musl"), x.all)
    T:arm("1004-cp6p: an installed rustup target is not reported missing",
        not has(x.all, "MISSING (tray-build): aarch64-unknown-linux-musl"), x.all)
else
    T:arm("1004-cp6p: macos-scoped rustup targets are filtered out on " .. PLAT, not has(x.all, "unknown-linux-musl"), x.all)
end

-- 5e. THE DECLARED SET MUST MATCH WHAT THE BUILD SCRIPT INVOKES (anti-drift).
--     A prerequisite is an UNINDENTED `command -v <t> ... || die`: an indented
--     one is guarded (xcrun under notarization), a bare probe has a fallback
--     (brew). Any scope counts as declared.
local BMT = fs.read("scripts/build-macos-tray.sh")
if BMT then
    local needs, seen = {}, {}
    for line in (BMT .. "\n"):gmatch("([^\n]*)\n") do
        local code = line:gsub("#.*", "")
        local t = code:match("^command %-v ([%l%-]+)")
        if t and code:find("|| die", 1, true) and not seen[t] then seen[t] = true; needs[#needs + 1] = t end
        for triple in code:gmatch("[%l%d_]+%-unknown%-linux%-musl") do
            if not seen[triple] then seen[triple] = true; needs[#needs + 1] = triple end
        end
    end
    local declared = {}
    for _, row in ipairs(SPEC) do if row.platforms:find("macos", 1, true) then declared[row.tool] = true end end
    local undeclared = {}
    for _, n in ipairs(needs) do if not declared[n] then undeclared[#undeclared + 1] = n end end
    T:arm("1004-cp6p: every prerequisite build-macos-tray.sh invokes is declared at tray-build scope", #undeclared == 0,
        "undeclared=[" .. table.concat(undeclared, ",") .. "]")
else
    T:arm("1004-cp6p: build-macos-tray.sh is missing, so the anti-drift arm cannot run", false, "")
end

-- 5. The check is wired into the gate: inline in build.sh, or (2266-4w3c) as
--    a gate step, which the gate runs from scripts/gate-steps.d/.
local wired = has(fs.read("build.sh"), "check-host-tools.sh") or has(fs.read("build.sh"), "test-host-tools.")
for _, f in ipairs(fs.walk("scripts/gate-steps.d")) do
    if f:match("%.step$") and has(fs.read(f), "test-host-tools.") then wired = true end
end
T:arm("the gate consults the host-tools check (build.sh or a gate step)", wired, "")

-- 6. EVERY DECLARED PLATFORM, FROM ANY HOST: for each declared platform, what
--    the probe REPORTS must exactly partition what the spec DECLARES — every
--    declared tool counted present or named missing, nothing else named. On a
--    forge, openssl is skipped by the probe entirely, so the declared set drops
--    it too (check-host-tools.sh's forge carve-out; arm 8 below).
local function split_commas(s)
    local out = {}
    for v in (s or ""):gmatch("[^,]+") do out[#out + 1] = v end
    return out
end
local platforms, pseen = {}, {}
for _, row in ipairs(SPEC) do
    for _, p in ipairs(split_commas(row.platforms)) do
        if not pseen[p] then pseen[p] = true; platforms[#platforms + 1] = p end
    end
end
table.sort(platforms)
local FORGE = env.get("TILLANDSIAS_HOST_KIND") == "forge"
local HOME = P(env.get("HOME") or "")
local CARGO_BIN = (env.get("CARGO_HOME") and P(env.get("CARGO_HOME")) or (HOME .. "/.cargo")) .. "/bin"
for _, p in ipairs(platforms) do
    local declared, dset = 0, {}
    for _, row in ipairs(SPEC) do
        if on(row.platforms, p) and not dset[row.tool] and not (FORGE and row.tool == "openssl") then
            dset[row.tool] = true; declared = declared + 1
        end
    end
    local out = check({ "--platform", p }).out
    -- A host without one of p's gate tools gets `missing:`, which carries no
    -- present count: supply the named tools as stubs and ask again (2268-kvxh).
    local named = {}
    local gate_missing = out:match("^missing:host%-tools:" .. p .. ":gate:(.*)$")
    if gate_missing then
        named = split_commas(gate_missing)
        mkdir("stub-" .. p)
        for _, m in ipairs(named) do write_exec("stub-" .. p .. "/" .. m, "#!/bin/sh\nexit 0\n") end
        out = check({ "--platform", p }, { PATH = SH_PATH, TILLANDSIAS_HOST_TOOL_PREFIXES = P(W.abs .. "/stub-" .. p) .. ":" .. CARGO_BIN
            .. ":" .. HOME .. "/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin" }).out
    end
    -- 1004-cp6p: the partition adds gate + tray-build present counts.
    local present, reported, formed = nil, {}, true
    local g, rest = out:match("^ok:host%-tools:" .. p .. ":gate:(%d+) present;(.*)$")
    if g then
        local t = rest:match("tray%-build:(%d+) present") or "0"
        present = tonumber(g) + tonumber(t)
        reported = split_commas(rest:match(", missing (.*)$"))
    else
        local m = out:match("^missing:host%-tools:" .. p .. ":gate:(.*)$")
        if m then reported = split_commas(m) else formed = false end
    end
    if not formed then
        T:arm("--platform " .. p .. " returns a well-formed verdict", false, "out=[" .. out .. "]")
    else
        local stray = {}
        for _, lst in ipairs{ named, reported } do
            for _, m in ipairs(lst) do if not dset[m] then stray[#stray + 1] = m end end
        end
        local seen_n = (present or 0) + #reported
        if #stray > 0 then
            T:arm("--platform " .. p .. " names only tools it declares", false, "stray=[" .. table.concat(stray, ",") .. "]")
        elseif seen_n ~= declared then
            T:arm("--platform " .. p .. " accounts for every declared tool", false,
                string.format("declared=%d seen=%d out=[%s]", declared, seen_n, out))
        else
            T:arm(string.format("--platform %s partitions its %d declared tool(s) exactly", p, declared), true, out)
        end
    end
end

-- 7. THE FALSIFIABLE HALF of arm 6 (which is close to tautological: probe and
--    fixture read the same spec). A platform name that is a SUBSTRING of a
--    declared one must select NOTHING, in BOTH scopes (1004-cp6p).
for _, bogus in ipairs{ "os", "mac", "inux" } do
    local out = check({ "--platform", bogus }).out
    T:arm("--platform " .. bogus .. " selects nothing (substring must not match)",
        out:match("^ok:host%-tools:%l*:gate:0 present; tray%-build:0 present$") ~= nil, "out=[" .. out .. "]")
end

-- 8 (1123-99jc). An installed rustup target is PRESENT even when rustup is off
-- PATH but in a standard prefix. Negative control: the same PATH with an empty
-- prefix reports them missing, so the positive arm is the resolution's doing.
mkdir("rprefix")
write_exec("rprefix/rustup", '#!/bin/sh\n[ "$1 $2 $3" = "target list --installed" ] && printf "aarch64-unknown-linux-musl\\nx86_64-unknown-linux-musl\\n"\nexit 0\n')
local NORUSTUP = farm("norustup", { "rustup" })
x = check({ "--platform", "macos" }, { PATH = NORUSTUP, TILLANDSIAS_HOST_TOOL_PREFIXES = P(W.abs .. "/rprefix") })
T:arm("1123-99jc: installed musl targets with rustup off PATH but in a prefix read as present",
    not has(x.all, "MISSING (tray-build): aarch64-unknown-linux-musl") and not has(x.all, "MISSING (tray-build): x86_64-unknown-linux-musl"), x.all)
x = check({ "--platform", "macos" }, { PATH = NORUSTUP, TILLANDSIAS_HOST_TOOL_PREFIXES = EMPTY })
T:arm("1123-99jc negative control: with no rustup anywhere the targets are missing",
    has(x.all, "MISSING (tray-build): aarch64-unknown-linux-musl"), x.all)

-- 8. FORGE EXEMPTION FOR OPENSSL (1080-4deb): ensure_ca_bundle early-returns on forge.
x = check({ "--platform", "linux" }, { PATH = SH_PATH, TILLANDSIAS_HOST_KIND = "forge" })
T:arm("forge host kind is exempt from openssl requirement", not has(x.out, "openssl"), got(x))

if unverified > 0 then
    log.raw(string.format("note: %d required entr(y/ies) have no cheap prover; the gate itself is their evidence", unverified))
end
T:finish()
