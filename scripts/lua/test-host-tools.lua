-- @env PATH HOME TMPDIR CARGO_HOME TILLANDSIAS_HOST_KIND TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_BIN
-- @trace spec:meta-orchestration
-- @trace order:989-ykks, order:1004-x9ua, order:1004-cp6p, order:1123-99jc, order:2799-xwtv
--
-- test-host-tools.lua — fixture for scripts/check-host-tools.sh. Ported from
-- scripts/test-host-tools.sh (2799-xwtv); same arms in the same order.
--
-- THE PACKET'S SECOND CRITERION is that this be verified on a host that is ACTUALLY MISSING
-- SOMETHING, "not only on a host where everything is present — the whole defect is that a
-- complete host cannot detect this". A complete host can only satisfy that by CONSTRUCTING
-- absence, and doing so soundly is harder than it looks:
--
--   * A non-executable shim in a PATH prefix DOES NOT HIDE ANYTHING. `command -v` skips it and
--     finds the real binary further along PATH. Measured 2026-09-03: a first attempt used
--     shims, reported "jq is not required", and proved nothing while looking like a measurement.
--   * Removing a PATH DIRECTORY removes unrelated siblings. Dropping /opt/homebrew/bin to hide
--     `timeout` also hides `gh`, and the resulting failure cannot be attributed.
--
-- So isolation is a SYMLINK FARM (a wrapper script on MSYS, where symlinks are copies): a
-- directory holding exactly the tools that should be present, used as the entire PATH. One
-- variable moves at a time.
--
-- Usage: tillandsias-plan script run scripts/lua/test-host-tools.lua
-- Verdict: ok:host-tools:<pass>/<total> | violation:host-tools:<n>-failed

local fixture = require "common.fixture"
local shell = require "common.shell"
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local CHECK = ROOT .. "/scripts/check-host-tools.sh"
local REALPATH = env.get("PATH") or ""
-- Git for Windows' bin/bash.exe is a wrapper that PREPENDS /ucrt64/bin:/usr/bin to whatever PATH it
-- is given, so a farm-only PATH leaked git (doris, msys 2026-12-11). usr/bin/bash.exe leaves PATH
-- alone. Everything that runs under a constructed PATH uses RAWSH; elsewhere it is SH.
local RAWSH = (SH:gsub("/bin/bash%.exe$", "/usr/bin/bash.exe"))
local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local HOME = envs("HOME") or "/tmp"
local pass, fail, unverified = 0, 0, 0
local function check(okv, label, detail)
    if okv then pass = pass + 1; out.line("ok   " .. label)
    else fail = fail + 1; out.line("FAIL " .. label); if detail then out.line("     " .. detail) end end
end
local function has(s, x) return (s or ""):find(x, 1, true) ~= nil end
local function lines(s) local t = {}; for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then t[#t + 1] = l end end; return t end

if not fs.exists("scripts/check-host-tools.sh") then verdict.emit("refused:host-tools:no-check:" .. CHECK, 2) end
local T = fixture.new("host-tools")  -- for its scratch only; this file keeps the .sh's own counts
local S = T:scratch()
local tmp = S.abs

local _, uname = (function() local r = proc.run{ argv = { "uname", "-s" }, timeout_ms = 10000 }; return r.code, text.trim(r.stdout or "") end)()
local PLAT = uname:lower():gsub("darwin", "macos")
if uname:match("^MINGW") or uname:match("^MSYS") or uname:match("^CYGWIN") then PLAT = "windows" end
local MSYS = PLAT == "windows"

local PLAN_BIN = envs("TILLANDSIAS_SCRIPT_RUNNER_BIN") or envs("TILLANDSIAS_PLAN_BIN") or fixture.plan_binary() or ""

-- The farm: every tool in the list that resolves on the REAL PATH, minus the skipped ones.
local FARM_TOOLS = "git jq cargo rustc rustup gh timeout gtimeout pkg-config curl shasum sha256sum plutil codesign xcrun podman python3 ruby awk sed grep tar gzip xz find sort head tail wc basename dirname mktemp chmod cp mv rm ln ls cat printf date hostname uname id stat openssl ssh-keygen nc pgrep lsof file diff comm tr cut env bash sh"
local LINK = MSYS and 'printf \'#!/bin/sh\\nexec "%s" "$@"\\n\' "$p" > "$dir/$t" && chmod +x "$dir/$t"' or 'ln -sf "$p" "$dir/$t" 2>/dev/null'
local function farm(dir, skips)
    local r = shell.run("host-tools-farm", 'dir="$1"; shift; rm -rf "$dir"; mkdir -p "$dir"\nfor t in ' .. FARM_TOOLS .. '; do\n  for s in "$@"; do [ "$t" = "$s" ] && continue 2; done\n  p="$(command -v "$t" 2>/dev/null)" && ' .. LINK .. '\ndone\nexit 0\n',
        { args = { dir, table.unpack(skips or {}) }, env = { PATH = REALPATH, HOME = HOME }, strict = false, timeout_ms = 60000 })
    -- 2799-xwtv (doris, msys): a farm that failed to build used to pass silently, and every
    -- arm below then read "absent" or "skipped, host lacks a tool" from an empty directory.
    if r.outcome ~= "ran" or r.code ~= 0 then check(false, "the farm builds: " .. dir, "outcome=" .. tostring(r.outcome) .. " rc=" .. tostring(r.code) .. " " .. (r.stderr or ""):sub(1, 200)) end
    return r.code
end
-- the guard under a chosen PATH and prefixes; stdout (and stderr when both)
local function run_check(path, prefixes, extra_args, both, extra_env)
    local e = { PATH = path or REALPATH, HOME = HOME }
    -- The list is COLON-separated, so a native-Windows C:/... entry splits into "C" and "/...":
    -- rewrite drive letters to the MSYS /c/... form (doris, msys 2026-12-11; a no-op elsewhere).
    if prefixes then e.TILLANDSIAS_HOST_TOOL_PREFIXES = ((":" .. prefixes:gsub("\\", "/")):gsub(":(%a):/", ":/%1/"):sub(2)) end
    if envs("CARGO_HOME") then e.CARGO_HOME = envs("CARGO_HOME") end
    if envs("TILLANDSIAS_HOST_KIND") then e.TILLANDSIAS_HOST_KIND = envs("TILLANDSIAS_HOST_KIND") end
    for k, v in pairs(extra_env or {}) do e[k] = v end
    local argv = { RAWSH, CHECK }
    for _, a in ipairs(extra_args or {}) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, cwd = ROOT, env = e, timeout_ms = 120000 }
    local o = text.trim(r.stdout or "")
    if both then o = (r.stdout or "") .. (r.stderr or "") end
    return o, r.code
end
local WHICH
local function resolves(path, tool)
    if not WHICH then WHICH = tmp .. "/which.sh"; fs.write(WHICH:sub(#ROOT + 2), 'command -v "$1" >/dev/null 2>&1\n') end
    local r = proc.run{ argv = { RAWSH, WHICH, tool }, env = { PATH = path, HOME = HOME }, timeout_ms = 10000 }
    return r.code == 0
end
local function where(tool)
    local r = shell.run("host-tools-where", 'command -v "$1" 2>/dev/null\n', { args = { tool }, env = { PATH = REALPATH, HOME = HOME }, strict = false, timeout_ms = 10000 })
    return r.code == 0 and text.trim(r.stdout or "") or nil
end
local function link(src, dst)
    if MSYS then fs.write(dst:sub(#ROOT + 2), '#!/bin/sh\nexec "' .. src .. '" "$@"\n'); T:must{ "chmod", "+x", dst }
    else T:must{ "ln", "-sf", src, dst } end
end
local function mkdir(name) fs.mkdir(S.rel .. "/" .. name); return tmp .. "/" .. name end
local function stub(path, body) fs.write(path:sub(#ROOT + 2), body); T:must{ "chmod", "+x", path } end

local SPEC = {}
for _, l in ipairs(lines((fs.read("scripts/host-tools-spec.txt") or ""):gsub("\r", ""))) do
    if not l:match("^%s*#") and l:match("%S") then SPEC[#SPEC + 1] = l end
end
local function fields(l) local f = {}; for x in (l .. "|"):gmatch("([^|]*)|") do f[#f + 1] = x end; return f end
local function inlist(list, x) return ("," .. list .. ","):find("," .. x .. ",", 1, true) ~= nil end

-- ── 1. the live verdict is well-formed ──
local o, rc = run_check()
local wf = o:match("^ok:host%-tools:[a-z]+:gate:%d+ present; tray%-build:%d+ present$")
    or o:match("^ok:host%-tools:[a-z]+:gate:%d+ present; tray%-build:%d+ present, missing [a-z0-9,._%-]+$")
    or o:match("^missing:host%-tools:[a-z]+:gate:[a-z0-9,._%-]+$")
check(wf ~= nil, "live verdict is well-formed: " .. o, "rc=" .. rc .. " out=[" .. o .. "]")

-- ── 2. a genuinely absent required tool is named, exit 1 ──
local ABSENT, EXTRA = "cargo", "cargo"
if uname == "Darwin" then ABSENT, EXTRA = "timeout", "gtimeout" end
local F = mkdir("farm"); farm(F, { ABSENT, EXTRA })
local NOPRE = mkdir("noprefix")
o, rc = run_check(F, NOPRE)
check(rc == 1 and o:match("^missing:host%-tools:" .. PLAT .. ":.*" .. ABSENT) ~= nil,
    "a genuinely absent required tool is named, exit 1 (" .. PLAT .. "/" .. ABSENT .. ")", "rc=" .. rc .. " out=[" .. o .. "]")
check(not resolves(F, ABSENT), "the farm actually hides the tool, so arm 2 means what it says")

-- ── 3. each spec row's prover, with and without its tool ──
local function run_prover(prover, path)
    local argv
    if prover:match("%.lua$") then argv = { PLAN_BIN, "script", "run", ROOT .. "/scripts/" .. prover }
    else argv = { SH, ROOT .. "/scripts/" .. prover } end
    local r = proc.run{ argv = argv, cwd = ROOT, env = { PATH = path, HOME = HOME, TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN_BIN }, timeout_ms = 300000 }
    local ls = lines(r.stdout or "")
    return ls[#ls] or ""
end
for _, l in ipairs(SPEC) do
    local f = fields(l)
    local tool, platforms, prover, expect = f[1], f[4] or "", f[5] or "", f[6] or ""
    if tool ~= "" and inlist(platforms, PLAT) then
        if prover == "-" then unverified = unverified + 1
        else
            local okp = true
            if prover:match("%.lua$") then
                if not fs.exists("scripts/" .. prover) then check(false, "prover for " .. tool .. " exists: " .. prover); okp = false
                elseif PLAN_BIN == "" then check(false, "a script runner resolves for the Lua prover " .. prover, "remedy: cargo build --release -p tillandsias-plan, or set TILLANDSIAS_SCRIPT_RUNNER_BIN"); okp = false end
            elseif not fs.exists("scripts/" .. prover) then check(false, "prover for " .. tool .. " exists: " .. prover); okp = false end
            if okp then
                local ctl = run_prover(prover, REALPATH)
                local F2 = mkdir("f2")
                if tool == "timeout" then farm(F2, { "timeout", "gtimeout" }) else farm(F2, { tool }) end
                local got = run_prover(prover, F2)
                if got:sub(1, #expect) == expect then check(true, "without " .. tool .. ", " .. prover .. " reports " .. expect)
                elseif got == ctl then
                    unverified = unverified + 1
                    check(true, "SKIP " .. tool .. "/" .. prover .. ": precondition does not hold here — the verdict is identical with and without the tool, so the prover never reached the dependency (both=[" .. got .. "])")
                else check(false, "without " .. tool .. ", " .. prover .. " reports " .. expect, "got=[" .. got .. "] with-tool=[" .. ctl .. "]") end
            end
        end
    end
end

-- ── 4. 1004-x9ua: off PATH but in a standard prefix resolves; truly absent still fails ──
local REQS = {}
for _, l in ipairs(SPEC) do local f = fields(l); if f[3] == "gate" and inlist(f[4] or "", PLAT) then REQS[#REQS + 1] = f[1] end end
local OFF, EMPTY = mkdir("offpath"), mkdir("empty")
local have_all = true
for _, t in ipairs(REQS) do local p = where(t); if p then link(p, OFF .. "/" .. t) else have_all = false end end
if have_all then
    local B = mkdir("bare"); farm(B, REQS)
    o, rc = run_check(B, OFF)
    check(rc == 0 and o:match("^ok:host%-tools:") ~= nil, "1004-x9ua: tools present in a standard prefix but off PATH resolve, not MISSING", "rc=" .. rc .. " out=[" .. o .. "]")
    local leaked = {}
    for _, t in ipairs(REQS) do if resolves(B, t) then leaked[#leaked + 1] = t end end
    check(#leaked == 0, "1004-x9ua: the bare farm really hides every required tool, so the arm above means what it says", "leaked=[" .. table.concat(leaked, ",") .. "]")
    o, rc = run_check(B, EMPTY)
    check(rc == 1 and o:match("^missing:host%-tools:" .. PLAT .. ":") ~= nil, "1004-x9ua: a tool absent from PATH and every prefix still fails, exit 1", "rc=" .. rc .. " out=[" .. o .. "]")
    local live = run_check()
    local liars = {}
    for _, t in ipairs(REQS) do
        if where(t) then
            local esc = t:gsub("%p", "%%%0")
            if live:match("[:,]" .. esc .. ",") or live:match("[:,]" .. esc .. "$") then liars[#liars + 1] = t end
        end
    end
    check(#liars == 0, "1004-x9ua: no verdict names a tool that is installed on this host (criterion 2)", "named=[" .. table.concat(liars, ",") .. "] verdict=[" .. live .. "]")
else
    check(true, "1004-x9ua: skipped both-sides arms — this host genuinely lacks a required tool, so the positive side cannot be constructed")
end
if PLAT == "macos" and where("gtimeout") then
    local GT = mkdir("gt")
    link(where("gtimeout"), GT .. "/gtimeout")
    for _, t in ipairs(REQS) do if t ~= "timeout" then local p = where(t); if p then link(p, GT .. "/" .. t) end end end
    local skips = { table.unpack(REQS) }; skips[#skips + 1] = "gtimeout"
    local B2 = mkdir("bare2"); farm(B2, skips)
    o, rc = run_check(B2, GT)
    check(rc == 0, "1004-x9ua: gtimeout alone satisfies the timeout requirement, as its consumer does", "rc=" .. rc .. " out=[" .. o .. "]")
end

-- ── 5. 1004-cp6p: scopes ──
local NT = mkdir("notray"); farm(NT, { "zig", "cargo-zigbuild" })
o, rc = run_check(NT, NOPRE)
check(rc == 0 and o:match("^ok:host%-tools:") ~= nil, "1004-cp6p: a tray-build-only shortfall does not fail the gate", "rc=" .. rc .. " out=[" .. o .. "]")
check(has(o, "tray-build:"), "1004-cp6p: the verdict names the tray-build scope it covered", "out=[" .. o .. "]")
local NG = mkdir("nogate"); farm(NG, { "cargo", "rustc" })
o, rc = run_check(NG, NOPRE)
check(rc == 1 and o:match("^missing:host%-tools:[a-z]*:gate:") ~= nil, "1004-cp6p: a missing gate-scope tool still fails, exit 1", "rc=" .. rc .. " out=[" .. o .. "]")
local RS = mkdir("rustupstub")
stub(RS .. "/rustup", '[ "$1" = target ] && { echo aarch64-unknown-linux-musl; exit 0; }\nexit 0\n')
o = run_check(RS .. ":" .. REALPATH, nil, nil, true)
if PLAT == "macos" then
    check(has(o, "x86_64-unknown-linux-musl"), "1004-cp6p: a missing rustup target is reported, naming the triple", "out=[" .. o .. "]")
    check(not has(o, "MISSING (tray-build): aarch64-unknown-linux-musl"), "1004-cp6p: an installed rustup target is not reported missing", "out=[" .. o .. "]")
else
    check(not has(o, "unknown-linux-musl"), "1004-cp6p: macos-scoped rustup targets are filtered out on " .. PLAT, "out=[" .. o .. "]")
end
-- anti-drift: every prerequisite build-macos-tray.sh invokes is declared at tray-build scope
local bmt = fs.read("scripts/build-macos-tray.sh")
if bmt then
    local need, declared = {}, {}
    for _, l in ipairs(lines(bmt)) do
        l = l:gsub("#.*", "")
        local n = l:match("^command %-v ([a-z%-]+)") ; if n and l:find("|| die", 1, true) then need[n] = true end
        for t in l:gmatch("([a-z0-9_]+%-unknown%-linux%-musl)") do need[t] = true end
    end
    for _, l in ipairs(SPEC) do local f = fields(l); if (f[4] or ""):find("macos", 1, true) then declared[f[1]] = true end end
    local und = {}
    for n in pairs(need) do if not declared[n] then und[#und + 1] = n end end
    table.sort(und)
    check(#und == 0, "1004-cp6p: every prerequisite build-macos-tray.sh invokes is declared at tray-build scope", "undeclared=[" .. table.concat(und, ",") .. "]")
else
    check(false, "1004-cp6p: build-macos-tray.sh is missing, so the anti-drift arm cannot run")
end

-- ── 6. the gate consults the host-tools check ──
local consulted = has(fs.read("build.sh"), "check-host-tools.sh")
if not consulted then
    local r = proc.run{ argv = { "git", "grep", "-l", "test-host-tools", "--", "scripts/gate-steps.d" }, cwd = ROOT, timeout_ms = 30000 }
    consulted = (r.stdout or "") ~= ""
end
check(consulted, "the gate consults the host-tools check (build.sh or a gate step)")

-- ── 7. --platform partitions each platform's declared tools exactly ──
local plats, seenp = {}, {}
for _, l in ipairs(SPEC) do for p in ((fields(l)[4] or "") .. ","):gmatch("([^,]*),") do if p ~= "" and not seenp[p] then seenp[p] = true; plats[#plats + 1] = p end end end
table.sort(plats)
local function split(s, sep) local t = {}; for x in (s .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do if x ~= "" then t[#t + 1] = x end end; return t end
for _, p in ipairs(plats) do
    local declared, nd = {}, 0
    for _, l in ipairs(SPEC) do
        local f = fields(l)
        if inlist(f[4] or "", p) and not declared[f[1]] and not (envs("TILLANDSIAS_HOST_KIND") == "forge" and f[1] == "openssl") then declared[f[1]] = true; nd = nd + 1 end
    end
    local out1 = run_check(REALPATH, nil, { "--platform", p })
    local named = {}
    if out1:match("^missing:host%-tools:" .. p .. ":") then
        named = split(out1:gsub("^missing:host%-tools:[a-z]+:gate:", ""), ",")
        local SP = mkdir("stub-" .. p)
        for _, m in ipairs(named) do stub(SP .. "/" .. m, "#!/bin/sh\nexit 0\n") end
        local ch = envs("CARGO_HOME") or (HOME .. "/.cargo")
        out1 = run_check(REALPATH, SP .. ":" .. ch .. "/bin:" .. HOME .. "/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin", { "--platform", p })
    end
    local missing, npresent = {}, nil
    if out1:match("^ok:host%-tools:" .. p .. ":") then
        local g, t = out1:match("^ok:host%-tools:[a-z]+:gate:(%d+) present; tray%-build:(%d+) present")
        npresent = (tonumber(g) or 0) + (tonumber(t) or 0)
        local m = out1:match(", missing (.*)$"); if m then missing = split(m, ",") end
    elseif out1:match("^missing:host%-tools:" .. p .. ":") then
        missing = split(out1:gsub("^missing:host%-tools:[a-z]+:gate:", ""), ",")
    else
        check(false, "--platform " .. p .. " returns a well-formed verdict", "out=[" .. out1 .. "]"); goto continue
    end
    do
        local stray = {}
        for _, lst in ipairs{ named, missing } do for _, m in ipairs(lst) do if not declared[m] then stray[#stray + 1] = m end end end
        local seen = (npresent or 0) + #missing
        if #stray > 0 then check(false, "--platform " .. p .. " names only tools it declares", "stray=[" .. table.concat(stray, ",") .. "]")
        elseif seen ~= nd then check(false, "--platform " .. p .. " accounts for every declared tool", "declared=" .. nd .. " seen=" .. seen .. " out=[" .. out1 .. "]")
        else check(true, "--platform " .. p .. " partitions its " .. nd .. " declared tool(s) exactly") end
    end
    ::continue::
end
for _, bogus in ipairs{ "os", "mac", "inux" } do
    local ob = run_check(REALPATH, nil, { "--platform", bogus })
    check(ob:match("^ok:host%-tools:[a-z]*:gate:0 present; tray%-build:0 present$") ~= nil, "--platform " .. bogus .. " selects nothing (substring must not match)", "out=[" .. ob .. "]")
end

-- ── 8. 1123-99jc: rustup off PATH but in a prefix ──
local RP = mkdir("rprefix")
stub(RP .. "/rustup", '#!/bin/sh\n[ "$1 $2 $3" = "target list --installed" ] && printf "aarch64-unknown-linux-musl\\nx86_64-unknown-linux-musl\\n"\nexit 0\n')
local NR = mkdir("norustup"); farm(NR, { "rustup" })
local rout = run_check(NR, RP, { "--platform", "macos" }, true)
check(not has(rout, "MISSING (tray-build): aarch64-unknown-linux-musl") and not has(rout, "MISSING (tray-build): x86_64-unknown-linux-musl"),
    "1123-99jc: installed musl targets with rustup off PATH but in a prefix read as present", "out=[" .. rout .. "]")
local rneg = run_check(NR, EMPTY, { "--platform", "macos" }, true)
check(has(rneg, "MISSING (tray-build): aarch64-unknown-linux-musl"), "1123-99jc negative control: with no rustup anywhere the targets are missing", "out=[" .. rneg .. "]")

-- ── 9. a forge does not require openssl ──
local fo = run_check(REALPATH, nil, { "--platform", "linux" }, false, { TILLANDSIAS_HOST_KIND = "forge" })
check(not has(fo, "openssl"), "forge host kind is exempt from openssl requirement", "out=[" .. fo .. "]")

local total = pass + fail
if unverified > 0 then out.line(("note: %d required entr(y/ies) have no cheap prover; the gate itself is their evidence"):format(unverified)) end
if fail == 0 then verdict.emit(("ok:host-tools:%d/%d"):format(pass, total), 0) end
verdict.emit(("violation:host-tools:%d-failed"):format(fail), 1)
