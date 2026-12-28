-- @trace order:1467-c8qg, order:2301-2r4s, spec:command-policies
-- @env PATH
--
-- test-host-kind-evidence-not-from-workspace.lua — forge evidence is the
-- container runtime's record of the FORGE IMAGE (image="…tillandsias-forge…" in
-- /run/.containerenv), never a file in the workspace and never the record's mere
-- presence. Ported from the .sh (2301-2r4s). Two holes this pins shut
-- (2026-09-28, yoga):
--   - a `.forge-startup-context.md` planted in a writable cwd made that cwd read
--     as a forge on bare metal (soft reset pre-authorised);
--   - every podman container has /run/.containerenv, so the builder toolbox
--     (where bare-metal gates run) read as a forge by presence alone.
--
-- Arms, each answered by `policy eval` of a soft reset (nothing is ever run:
-- forge => ok:policy:soft-reset:forge-preauthorised, else consent:policy:soft-reset):
--   1  a planted marker in the cwd is ignored                          (host)
--   2  same marker: the bridge asks, and a grant is not refused as a forge
--   3  a /run/.containerenv naming the forge image reads forge    (namespace)
--   4  one naming the toolbox image, the forge-base stage or a look-alike does not
--   5  no /run/.containerenv at all reads bare metal              (namespace)
--   6  the REAL builder toolbox reads not-forge              (when it exists)
-- Arms 3-5 put a tmpfs over /run inside `unshare -rm`, so they run on any Linux
-- host that allows unprivileged user namespaces; elsewhere a NAMED skip. Arms
-- 1-2 need a host that is not itself a forge.
--
-- Pre-fix: FAILS at arm 1 (forge-preauthorised) and arm 4 (presence = forge).
-- Verdict: PASS: host-kind-evidence-not-from-workspace | violation:host-kind-evidence-not-from-workspace:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("host-kind-evidence-not-from-workspace")
local W = T:scratch()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-runnable-plan-binary") end
local FORGE, BARE = "ok:policy:soft-reset:forge-preauthorised", "consent:policy:soft-reset"
local C = W.abs .. "/cwd"
local E = { TILLANDSIAS_CONSENT_DIR = W.abs .. "/consent", TILLANDSIAS_POLICY_AUDIT_LOG = W.abs .. "/audit.jsonl" }
fs.mkdir(W.rel .. "/cwd")
fs.write(W.rel .. "/cwd/.forge-startup-context.md", "# Forge Startup Context\n\n**Project**: planted\n")
local RESET = { "tillandsias", "--reset-state" }
local skipped = 0
local function skip(why) skipped = skipped + 1; out.line("skip: " .. why) end
-- argv run in the planted cwd; env merged over E
local function run(argv, extra)
    local e = {}
    for k, v in pairs(E) do e[k] = v end
    for k, v in pairs(extra or {}) do e[k] = v end
    argv.cwd = C; argv.env = e; argv.timeout_ms = 30000
    local r = T:run(argv)
    return r.code, text.trim(r.stdout or "")
end
local function with_reset(argv)
    for _, a in ipairs(RESET) do argv[#argv + 1] = a end
    return argv
end

-- This host's own regime, by the same rule the binary applies.
local rec = T:run{ fixture.posix_shell(), "-s", timeout_ms = 10000,
    stdin = "[ -r /run/.containerenv ] && cat /run/.containerenv\nexit 0\n" }
local in_forge = false
for _, l in ipairs(text.lines(rec.stdout or "")) do
    local img = l:match('^image="([^"]+)"$')
    if img then
        img = img:gsub("@[^@]*$", ""):gsub("^.*/", "")
        if img == "tillandsias-forge" or img:match("^tillandsias%-forge:[^:]*$") then in_forge = true end
    end
end

-- ── 1, 2 ──────────────────────────────────────────────────────────────────
if in_forge then
    skip("arms 1, 2: this host is a forge; run on a host that is not")
else
    local rc, o = run(with_reset{ PLAN, "policy", "eval", "--cwd", C, "--" })
    T:arm("1 a planted cwd marker is not forge evidence", rc == 4 and o == BARE, "rc=" .. tostring(rc) .. " out=[" .. o .. "]")
    local rb = run{ PLAN, "policy", "classify-bash", "--command", table.concat(RESET, " "), "--cwd", C }
    local rg, g = run(with_reset{ PLAN, "policy", "consent", "grant", "soft-reset", "--root", C, "--" })
    T:arm("2 the bridge asks and a grant is not refused as a forge",
        rb == 4 and rg == 0 and g:sub(1, 21) == "ok:consent:soft-reset",
        "bridge rc=" .. tostring(rb) .. " grant rc=" .. tostring(rg) .. " out=[" .. g .. "]")
    -- Arm 2 minted a token; later arms must not be able to spend it.
    E.TILLANDSIAS_CONSENT_DIR = W.abs .. "/consent-after"
end

-- ── 3, 4, 5: simulated container records ──────────────────────────────────
fs.write(W.rel .. "/ns.sh", [==[
mount -t tmpfs none /run || exit 97
[ -n "$3" ] && printf 'engine="podman-5"\nname="x"\nimage="%s"\nrootless=1\n' "$3" >/run/.containerenv
cd "$2" || exit 98
exec "$1" policy eval -- tillandsias --reset-state
]==])
local function ns(image) return run{ "unshare", "-rm", "bash", W.abs .. "/ns.sh", PLAN, C, image } end
local prc, probe = nil, ""
if fixture.which("unshare") then prc, probe = ns("") end
if prc == nil or prc >= 97 or probe == "" then
    skip("arms 3, 4, 5: unprivileged user namespaces with a /run tmpfs are unavailable here (rc=" .. tostring(prc) .. ")")
else
    local _, f = ns("localhost/tillandsias-forge:v0.5.1")
    T:arm("3 a record naming the forge image reads forge", f == FORGE, f)
    local _, tb = ns("registry.fedoraproject.org/fedora-toolbox:44")
    local _, base = ns("localhost/tillandsias-forge-base:v1")
    local _, like = ns("docker.io/evil/not-tillandsias-forge:v1")
    T:arm("4 a toolbox, forge-base or look-alike image is not a forge", tb == BARE and base == BARE and like == BARE,
        "toolbox [" .. tb .. "] base [" .. base .. "] look-alike [" .. like .. "]")
    T:arm("5 no container record reads bare metal", probe == BARE, probe)
end

-- ── 6: the real builder toolbox ───────────────────────────────────────────
-- Under the litmus runner PATH starts with its podman shim, which routes through
-- the Rust facade and swallows the exec'd command's stdout, so the arm read []
-- (land85 relay). toolbox must reach the real podman.
local keep = {}
for d in (env.get("PATH") or ""):gmatch("[^:]+") do
    if not d:find("/litmus%-runtime/bin$") then keep[#keep + 1] = d end
end
local real_path = { PATH = table.concat(keep, ":") }
if in_forge or not fixture.which("toolbox") or not fixture.which("podman")
    or run({ "podman", "container", "exists", "tillandsias-builder" }, real_path) ~= 0 then
    skip("arm 6: no tillandsias-builder toolbox on this host")
else
    local _, t = run(with_reset{ "toolbox", "run", "-c", "tillandsias-builder", PLAN, "policy", "eval", "--" }, real_path)
    T:arm("6 the real builder toolbox is not a forge", t == BARE, "toolbox answered [" .. t .. "]")
end
out.line("summary: pass=" .. T.passed .. " fail=" .. #T.failed .. " skipped=" .. skipped)
T:finish({ ok = function() return "PASS: host-kind-evidence-not-from-workspace" end })
