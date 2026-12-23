#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME FORGE_AFFORDANCES_LIST
-- @trace order:2865-vqbj
--
-- test-forge-push-affordances.lua — a forge holds no GitHub token, so `gh`
-- there is a shim that names the push lane, and every refusal a forge agent
-- can hit names its alternative.
--
-- Arms:
--   1 SHIM     the real images/default/cli/gh prints exactly the one line on
--              stderr, nothing on stdout, exits 1, and touches no stdin,
--              popen or execute (so it cannot hang or prompt), for several argvs
--   2 WIRED    the Containerfile copies the shim and links it into /usr/local/bin
--   3 REMEDY   every refusal emitter under images/default (a line that writes
--              a "refused:" token) has a remedy:/instead/alternative within
--              its window; cli/ and the push helper have none, internal
--              plumbing is held at a per-file baseline that may only shrink
--   4 SCAN     the scan saw at least FLOOR emitters (a blind scan is green)
--   5 SHEBANG  this script is 100755 and starts with the runner shebang, so a
--              direct run is not "Permission denied" (the sweep over every
--              existing script is its own change, after the fixture reds it
--              surfaces are fixed)
--   6 DIRECT   ./scripts/lua/<this file> --direct-probe, run from bash with
--              tillandsias-plan on PATH, reaches the runner and says ok
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-push-affordances.lua
-- Verdict: ok:forge-push-affordances:<n> arms | violation:...

if arg and arg[1] == "--direct-probe" then verdict.ok("ok:forge-push-affordances:direct-probe") end
local fixture = require "common.fixture"
local T = fixture.new("forge-push-affordances")
local ROOT = fixture.repo_root()
local SHIM = "images/default/cli/gh"
local LINE = "no gh needed here: commit, then `git push origin HEAD:work/<order>`; the coordinator opens the PR\n"

-- ── 1 SHIM ────────────────────────────────────────────────────────────────
local src = fs.read(SHIM) or ""
local function run_shim(args)
    local so, se, stop, touched = {}, {}, {}, {}
    local function sink(t) return { write = function(self, ...) for _, v in ipairs({ ... }) do t[#t + 1] = v end return self end,
        flush = function(self) return self end } end
    local function trap(name) return function() touched[#touched + 1] = name; error(stop) end end
    local world = { string = string, table = table, ipairs = ipairs, pairs = pairs, tostring = tostring, type = type,
        arg = { [0] = ROOT .. "/" .. SHIM, table.unpack(args) },
        io = { stdout = sink(so), stderr = sink(se), read = trap("io.read"), lines = trap("io.lines"),
            stdin = { read = trap("stdin"), lines = trap("stdin") }, popen = trap("io.popen") },
        os = { getenv = function() return nil end, execute = trap("os.execute"),
            exit = function(c) stop.code = c; error(stop) end } }
    local f, why = load((src:gsub("^#![^\n]*", "")), "=gh", "t", world)
    if not f then return "", "load: " .. tostring(why), -1, touched end
    local ok, got = pcall(f)
    if not ok and got ~= stop then se[#se + 1] = "error: " .. tostring(got) end
    return table.concat(so), table.concat(se), stop.code, touched
end
local bad = {}
for _, argv in ipairs({ {}, { "pr", "create", "--fill" }, { "auth", "login" }, { "repo", "view" } }) do
    local o, e, c, t = run_shim(argv)
    if o ~= "" or e ~= LINE or c ~= 1 or #t > 0 then
        bad[#bad + 1] = table.concat(argv, " ") .. " -> out=" .. o .. " err=" .. e .. " code=" .. tostring(c)
            .. " touched=" .. table.concat(t, ",")
    end
end
T:arm("1 SHIM gh prints the one line, exits 1, reads nothing", #bad == 0, table.concat(bad, "; "))

-- ── 2 WIRED ───────────────────────────────────────────────────────────────
local cf = fs.read("images/default/Containerfile") or ""
T:arm("2 WIRED the image copies the shim and links it ahead of /usr/bin/gh",
    text.contains(cf, "COPY cli/gh /opt/agents/tillandsias-cli/bin/gh")
        and text.contains(cf, "ln -sf /opt/agents/tillandsias-cli/bin/gh /usr/local/bin/gh"), "Containerfile")

-- ── 3 REMEDY / 4 SCAN ─────────────────────────────────────────────────────
-- An emitter writes a refused: token: the token sits inside a string on a line
-- that prints (printf/echo/print/write/die/refuse/warn/log). A case pattern or a
-- comparison that only READS a token is not an emitter. The window is the
-- emitter line and the WINDOW lines after it (a remedy printed right below).
local WINDOW, FLOOR = 4, 30
local EMIT = { "printf", "echo%s", "print%(", "write%(", "die%s*%(", "%f[%w_]die%s", "%f[%w_]refuse%s*%(", "%f[%w_]refuse%s", "warn%s*%(", "trace_lifecycle", "log%s*%(", "error%s*%(", "format%(", "console%.", "emit%s*%(" }
local function is_emitter(l)
    local code = l:gsub("^%s+", "")
    if code:sub(1, 1) == "#" or code:sub(1, 2) == "--" or code:sub(1, 2) == "//" then return false end
    if not l:find("[\"']refused:") and not l:find("[\"'`][^\"'`]*refused:%w") then return false end
    if code:match("^[%w%*:%-_\"'|]+%)") then return false end -- shell case arm
    if l:find("==%s*[\"']refused:") or l:find("~=%s*[\"']refused:") or l:find("startswith") then return false end
    for _, w in ipairs(EMIT) do if l:find(w) then return true end end
    return false
end
local function has_remedy(s)
    s = s:lower()
    return s:find("remedy", 1, true) or s:find("instead", 1, true) or s:find("alternative", 1, true)
end
local files = {}
for p in (proc.run({ argv = { "git", "ls-files", "images/default" } }).stdout or ""):gmatch("[^\n]+") do
    if not p:find("/cheatsheets/", 1, true) and not p:find("/skills/", 1, true) and not p:find("/locales/", 1, true)
        and not p:find("%.md$") and not p:find("policy%-bin/") then files[#files + 1] = p end
end
local emitters, missing = 0, {}
for _, p in ipairs(files) do
    local body = fs.read(p)
    if body and not body:find("\0", 1, true) then
        local lines = {}
        for l in (body .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
        for i, l in ipairs(lines) do
            if is_emitter(l) then
                emitters = emitters + 1
                local win = table.concat(lines, "\n", i, math.min(#lines, i + WINDOW))
                if not has_remedy(win) then missing[#missing + 1] = p .. ":" .. i end
            end
        end
    end
end
if env.get("FORGE_AFFORDANCES_LIST") then for _, m in ipairs(missing) do print("remedy-less: " .. m) end end
-- Ratchet: the agent-facing tools (cli/, the push helper) carry no remedy-less
-- refusal at all. Internal startup plumbing (lifecycle-log lines an agent does
-- not read) is held at today's per-file count: it may shrink, never grow.
-- Lower a count here when you add a remedy; never raise one.
local BASELINE = {
    ["images/default/config-overlay/mcp/forge-plan-resources.lua"] = 2,
    ["images/default/config-overlay/mcp/forge-plan.sh"] = 1,
    ["images/default/entrypoint-forge-opencode.sh"] = 1,
    ["images/default/forge-expert-corpus.sh"] = 1,
    ["images/default/lib-common.sh"] = 5,
    ["images/default/lib-embed-endpoint.sh"] = 1,
    ["images/default/lib-expert-capability.sh"] = 1,
    ["images/default/lib-experts-probe.sh"] = 1,
    ["images/default/lib-inference-state.sh"] = 1,
    ["images/default/lib-ledger-freshness.sh"] = 1,
    ["images/default/lib-local-models.sh"] = 1,
    ["images/default/lib-mcp-build-id.sh"] = 1,
    ["images/default/lib-project-engine-capability.sh"] = 1,
    ["images/default/lua/local-models.lua"] = 11,
    ["images/default/lua/opencode-cloud-agents.lua"] = 4,
}
local per, over = {}, {}
for _, m in ipairs(missing) do local p = m:match("^(.-):%d+$"); per[p] = (per[p] or 0) + 1 end
for p, n in pairs(per) do
    if n > (BASELINE[p] or 0) then over[#over + 1] = p .. " has " .. n .. " (baseline " .. (BASELINE[p] or 0) .. ")" end
end
table.sort(over)
local listed = {}
for _, m in ipairs(missing) do if not BASELINE[m:match("^(.-):%d+$")] then listed[#listed + 1] = m end end
T:arm("3 REMEDY no forge refusal outside the baseline lacks its alternative (" .. #missing .. " held)", #over == 0,
    table.concat(over, "; ") .. " :: " .. table.concat(listed, " "))
T:arm("4 SCAN the scan saw at least " .. FLOOR .. " emitters (saw " .. emitters .. ")", emitters >= FLOOR,
    "files=" .. #files)

-- ── 5 SHEBANG / 6 DIRECT ──────────────────────────────────────────────────
-- Operator 2026-12-14: a forge agent ran ./scripts/lua/<x>.lua and met the
-- shell's "Permission denied". The fix is an exec-able shebang that dispatches
-- through the plan runner, at mode 100755. This change gives it to the script
-- it adds; the sweep over the existing scripts is a separate change.
local SHEBANG = "#!/usr/bin/env -S tillandsias-plan script run"
local wrong = {}
local ls = proc.run({ argv = { "git", "ls-files", "-s", "scripts/lua" } }).stdout or ""
local seen = 0
for mode, path in ls:gmatch("(%d+) %x+ %d+\t([^\n]+)") do
    if path == "scripts/lua/test-forge-push-affordances.lua" then
        seen = seen + 1
        local first = ((fs.read(path) or ""):match("^([^\n]*)") or ""):gsub("\r$", "")
        if mode ~= "100755" or first ~= SHEBANG then wrong[#wrong + 1] = path .. " (" .. mode .. ")" end
    end
end
T:arm("5 SHEBANG this script is 100755 with the runner shebang (" .. #wrong .. " of " .. seen .. " not)",
    #wrong == 0 and seen == 1, table.concat(wrong, " ", 1, math.min(#wrong, 20)))

-- The forge shape: tillandsias-plan on PATH, the script run by path with no
-- interpreter named, from a shell. This file runs itself with --direct-probe.
local pb = fixture.plan_binary() or ""
local dir = pb:match("^(.*)/") or ""
local path0 = env.get("PATH") or "/usr/bin:/bin"
local sep = path0:find(";", 1, true) and ";" or ":"
local shell = require "common.shell"
local r = shell.run("direct-lua", "./scripts/lua/test-forge-push-affordances.lua --direct-probe",
    { env = { PATH = dir .. sep .. path0, HOME = env.get("HOME") }, timeout_ms = 120000, strict = false })
local out = (r.stdout or "") .. (r.stderr or "")
T:arm("6 DIRECT ./scripts/lua/<x>.lua runs through the plan runner", r.code == 0 and text.contains(out, "ok:forge-push-affordances:direct-probe"),
    "code=" .. tostring(r.code) .. " " .. out:sub(1, 300))
T:finish()
