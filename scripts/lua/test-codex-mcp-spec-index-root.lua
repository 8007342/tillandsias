#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME USER LANG
-- @trace order:2830-svmj, order:1667-jna9, order:919-vvyv, spec:expert-serve-grounded-pipeline
--
-- test-codex-mcp-spec-index-root.lua — in the codex lane the forge-plan MCP child resolves the
-- SAME spec-index root the launcher builds into. Codex starts a stdio MCP server with only
-- HOME LANG PATH PWD SHLVL USER, so register-experts.sh must forward the root at registration.
--
-- The launcher side is the real lib-common.sh _forge_spec_index_root_for_session (a cold,
-- read-only durable root is repointed at $TILLANDSIAS_PROJECT_CACHE/spec-index), followed in the
-- same shell by the real register-experts.sh against the codex stub and a scratch CODEX_HOME,
-- the order entrypoint-forge-codex.sh runs them in. The reader side is the real resolution block
-- of forge-plan.sh and the real tillandsias-plan, each under codex's stripped env plus the env
-- the registration recorded.
--
--   1 the launcher repoints the root      2 forge-plan is registered with that root
--   3 forge-plan.sh resolves the launcher's root   4 tillandsias-plan sees the build in it
--   5 negative control: without the forward the reader falls to <checkout>/.cache/spec-index
--   6 no *TOKEN* *KEY* *SECRET* variable, nor the planted TILLANDSIAS_PLANTED_MARKER, is forwarded
--
-- Usage: tillandsias-plan script run scripts/lua/test-codex-mcp-spec-index-root.lua
-- Verdict: ok:codex-mcp-spec-index-root:<n> arms | violation:... | skip:...:no-jq

local fixture = require "common.fixture"
local T = fixture.new("codex-mcp-spec-index-root")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
if not fixture.which("j" .. "q") then T:skip("no-jq") end
local HELPER = ROOT .. "/images/default/config-overlay/codex/register-experts.sh"
local STUB = ROOT .. "/scripts/fixtures/codex-mcp-stub.sh"

local w = T:scratch()
fs.mkdir(w.rel .. "/overlay/mcp")
for _, n in ipairs{ "forge-plan", "project-info", "host-browser" } do
    fs.write(w.rel .. "/overlay/mcp/" .. n .. ".sh", fs.read("images/default/config-overlay/mcp/" .. n .. ".sh"))
    T:must{ "chmod", "+x", w.abs .. "/overlay/mcp/" .. n .. ".sh" }
end
-- A fake podman: the volume rung must not reach this host's real store.
fs.mkdir(w.rel .. "/bin")
fs.write(w.rel .. "/bin/podman", "#!/bin/sh\nexit 1\n")
T:must{ "chmod", "+x", w.abs .. "/bin/podman" }
local PATH = w.abs .. "/bin:" .. env.get("PATH")
-- The forge checkout the codex lane runs in (cwd of every MCP child).
fs.mkdir(w.rel .. "/checkout/plan")
fs.write(w.rel .. "/checkout/plan/index.yaml", "packets: []\n")
local CHECKOUT = w.abs .. "/checkout"
-- The launcher's cold durable root: empty and read-only, as the volume mount is in-forge.
fs.mkdir(w.rel .. "/durable")
T:must{ "chmod", "555", w.abs .. "/durable" }
if T:run{ "touch", w.abs .. "/durable/probe" }.code == 0 then T:skip("a-read-only-folder-is-writable-here (root, or Windows)") end
local CACHE = w.abs .. "/project-cache"

-- The negative-control helper: the same script with the forge-plan forward removed.
local NOFWD = w.abs .. "/register-experts-noforward.sh"
local src = fs.read("images/default/config-overlay/codex/register-experts.sh")
local stripped, hits = src:gsub("\nforge%-plan [^\n]*\n", "\nforge-plan\n")
fs.write(w.rel .. "/register-experts-noforward.sh", stripped)
T:must{ "chmod", "+x", NOFWD }

local LAUNCH = [[
set -eu
trace_lifecycle() { :; }
eval "$(awk '/^_forge_spec_index_root_for_session\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$LIB")"
_forge_spec_index_root_for_session
printf 'LAUNCHER=%s\n' "${FORGE_SPEC_INDEX_ROOT:-}"
"$REGISTER"
]]

-- The shell bodies run as files, never on stdin (2775-rq38).
fs.write(w.rel .. "/launch.sh", LAUNCH)

-- Launch in a clean env: the entrypoint shell's variables plus planted credentials the guard
-- arm watches for.
local function launch(tag, register)
    local home = w.abs .. "/" .. tag
    fs.mkdir(w.rel .. "/" .. tag .. "/.codex")
    local r = T:run{ "env", "-i", "PATH=" .. PATH, "HOME=" .. home, "CODEX_HOME=" .. home .. "/.codex",
        "CODEX_BIN=" .. STUB, "TILLANDSIAS_CONFIG_OVERLAY_ROOT=" .. w.abs .. "/overlay",
        "LIB=" .. ROOT .. "/images/default/lib-common.sh", "REGISTER=" .. register,
        "FORGE_SPEC_INDEX_ROOT=" .. w.abs .. "/durable", "TILLANDSIAS_PROJECT_CACHE=" .. CACHE,
        "TILLANDSIAS_CONTROL_SOCKET=/run/host/tillandsias-mcp/mcp.sock",
        "GITHUB_TOKEN=fixture-token", "OPENAI_API_KEY=fixture-key", "TILLANDSIAS_PLANTED_MARKER=fixture-marker",
        "GH_TOKEN=fixture-token", "ANTHROPIC_API_KEY=fixture-key",
        SH, w.abs .. "/launch.sh", cwd = CHECKOUT, timeout_ms = 60000 }
    if r.status ~= "exited" or r.code ~= 0 then
        T:refuse("launch-failed", tag .. ": " .. tostring(r.status) .. " " .. (r.stdout or "") .. (r.stderr or ""))
    end
    local l = r.stdout:match("LAUNCHER=([^\n]*)") or ""
    local ls = T:run{ "env", "-i", "PATH=" .. PATH, "HOME=" .. home, "CODEX_HOME=" .. home .. "/.codex",
        STUB, "mcp", "list", "--json", timeout_ms = 30000 }
    if ls.status ~= "exited" or ls.code ~= 0 then T:refuse("list-failed", tostring(ls.status) .. " " .. (ls.stderr or "")) end
    local ok, j = pcall(json.parse, ls.stdout or "")
    if not ok or type(j) ~= "table" then T:refuse("list-unreadable", ls.stdout) end
    local envs = {}
    for _, s in ipairs(j) do envs[s.name] = (s.transport and type(s.transport.env) == "table") and s.transport.env or {} end
    return l, envs, home
end

-- Codex's stripped MCP env (measured, 1667-jna9) plus what the registration recorded.
local function mcp_env(home, registered)
    local e = { "env", "-i", "HOME=" .. home, "LANG=" .. (env.get("LANG") or "C.UTF-8"), "PATH=" .. PATH,
        "PWD=" .. CHECKOUT, "SHLVL=1", "USER=" .. (env.get("USER") or "forge") }
    local keys = {}
    for k in pairs(registered or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do e[#e + 1] = k .. "=" .. tostring(registered[k]) end
    return e
end

local READ = [[
eval "$(awk '/^# >>> BEGIN spec-index resolution/{p=1} p{print} /^# <<< END spec-index resolution/{exit}' "$1")"
_tillandsias_spec_index_paths | sed -n 1p
]]
fs.write(w.rel .. "/read.sh", READ)
local function reader_root(home, registered)
    local argv = mcp_env(home, registered)
    for _, a in ipairs{ SH, w.abs .. "/read.sh", ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh" } do argv[#argv + 1] = a end
    argv.cwd, argv.timeout_ms = CHECKOUT, 30000
    local r = T:run(argv)
    if r.status ~= "exited" or r.code ~= 0 then T:refuse("reader-failed", tostring(r.status) .. " " .. (r.stderr or "")) end
    return text.trim(r.stdout or "")
end

local PLAN = fixture.plan_binary()
local function binary_sees_build(home, registered)
    local argv = mcp_env(home, registered)
    for _, a in ipairs{ PLAN, "experts-retrieve", "--", "spec index root" } do argv[#argv + 1] = a end
    argv.cwd, argv.timeout_ms = CHECKOUT, 60000
    local r = T:run(argv)
    if r.status ~= "exited" then T:refuse("plan-binary-failed", tostring(r.status) .. " " .. tostring(r.why)) end
    return text.contains(r.stdout or "", '"not-ready"'), (r.stdout or "") .. (r.stderr or "")
end

local WANT = CACHE .. "/spec-index"
local launcher, envs, home = launch("forward", HELPER)
T:arm("1 the launcher repoints the cold read-only root at the project cache", launcher == WANT, launcher)
local fp = envs["forge-plan"] or {}
T:arm("2 forge-plan is registered with the launcher's root and the project cache",
    fp.FORGE_SPEC_INDEX_ROOT == launcher and fp.TILLANDSIAS_PROJECT_CACHE == CACHE and fp.FORGE_SPEC_INDEX_DIR == nil,
    json.encode and json.encode(fp) or "env")
local got = reader_root(home, fp)
T:arm("3 forge-plan.sh under codex's env resolves the launcher's root", got == launcher, got)

-- A live build in the launcher's root: the reader that looks there answers not-ready.
fs.mkdir(w.rel .. "/project-cache/spec-index/.build.lock")
fs.write(w.rel .. "/project-cache/spec-index/.build.progress", "3 10\n")
if PLAN == "" then
    T:arm("4 tillandsias-plan resolves the launcher's root", false, "no plan binary resolved")
else
    local seen, out_ = binary_sees_build(home, fp)
    T:arm("4 tillandsias-plan under codex's env sees the build in the launcher's root", seen, out_)
end

local l2, envs2, home2 = launch("noforward", NOFWD)
local fp2 = envs2["forge-plan"] or {}
local got2 = reader_root(home2, fp2)
local neg_bin = true
if PLAN ~= "" then neg_bin = not binary_sees_build(home2, fp2) end
T:arm("5 negative control: without the forward the reader falls to the checkout",
    hits == 1 and l2 == WANT and table.is_empty(fp2) and got2 == CHECKOUT .. "/.cache/spec-index" and neg_bin,
    "hits=" .. hits .. " got=" .. got2 .. " bin-not-ready=" .. tostring(not neg_bin))

local leaked = {}
for name, e in pairs(envs) do
    for k in pairs(e) do
        local u = k:upper()
        if u:find("TOKEN", 1, true) or u:find("KEY", 1, true) or u:find("SECRET", 1, true) or u == "TILLANDSIAS_PLANTED_MARKER" then
            leaked[#leaked + 1] = name .. ":" .. k
        end
    end
end
T:arm("6 no *TOKEN* *KEY* *SECRET* variable is forwarded to any server", #leaked == 0, table.concat(leaked, " "))
T:must{ "chmod", "755", w.abs .. "/durable" }
T:finish()
