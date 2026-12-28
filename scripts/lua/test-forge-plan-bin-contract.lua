#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2690-3msj, order:1750-a4re, spec:default-image
-- @env PATH
-- @env FORGE_PLAN_CONTRACT_BASE
--
-- test-forge-plan-bin-contract.lua — the forge's tillandsias-plan STAGING
-- CONTRACT (2690-3msj), shared by every platform that builds a forge image:
--
--   staged path   images/default/policy-bin/tillandsias-plan (static musl ELF)
--   refusal       refused:forge-image:no-plan-binary
--   opt-out       TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 (env; build arg in the image)
--   release       refused:forge-image:plan-optional-in-release when the opt-out
--                 meets --release, --ci-full or TILLANDSIAS_RELEASE_BUILD=1
--   honoured      a WARNING line naming the variable and the consequence
--   helpers       refused:no-plan-binary:<caller> on stderr and the lifecycle log
--
-- Static arms read the sources; each has a NEGATIVE CONTROL that runs the same
-- check on the pre-fix text (git show <base>:<path>, base = the commit before
-- this order touched the file) and must see it FAIL. Behavioural arms run the
-- real shell in a scratch tree with a stub toolchain: no cargo, no image build.
--
-- Arm 9 (land run 268): every staged policy-bin file is gitignored; 9n drops
-- the source-commit line and must see it untracked.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-plan-bin-contract.lua

local NAME = "forge-plan-bin-contract"
local fixture = require "common.fixture"
local SH = fixture.posix_shell()
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
-- The pre-fix base for the negative controls: the commit whose Containerfile
-- still carried the silent skip (21f29e89c, land of #2077).
local BASE = env.get("FORGE_PLAN_CONTRACT_BASE") or "21f29e89c"
local REL = "target/plan-scratch/forge-plan-contract-" .. time.iso_utc():gsub("[^%w]", "") .. "-" .. tostring(math.random(100000, 999999))
local W = ROOT .. "/" .. REL

local failed, total = {}, 0
local function arm(name, cond, got)
    total = total + 1
    got = got and tostring(got):gsub("\n", " | ") or nil
    if cond then out.line("ok:   " .. name) else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got))
        failed[#failed + 1] = name
    end
end
local function has(s, needle) return s ~= nil and s:find(needle, 1, true) ~= nil end
local function base_text(path)
    local r = proc.run({ argv = { "git", "show", BASE .. ":" .. path }, timeout_ms = 30000 })
    if r.code ~= 0 then verdict.could_not_run(NAME, "git show " .. BASE .. ":" .. path .. " failed (set FORGE_PLAN_CONTRACT_BASE)") end
    return r.stdout or ""
end

-- ── 1 Containerfile: no silent skip; a named refusal; the opt-out warns ─────
local function containerfile_ok(cf)
    return has(cf, "ARG TILLANDSIAS_FORGE_PLAN_OPTIONAL=0")
        and has(cf, "refused:forge-image:no-plan-binary")
        and has(cf, "WARNING: TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 honoured")
        and has(cf, "/usr/local/bin/tillandsias-plan --version")
        and not has(cf, "[ ! -e /usr/local/lib/tillandsias/policy-bin/tillandsias-plan ] \\\n         ||")
        and (cf:match("refused:forge%-image:no%-plan%-binary.-exit 1; ") ~= nil)
end
arm("1 Containerfile refuses a context without the binary (named, exit 1), warns on the opt-out, runs --version",
    containerfile_ok(fs.read("images/default/Containerfile")))
arm("1n NEGATIVE CONTROL: the pre-fix Containerfile (silent skip) fails arm 1",
    not containerfile_ok(base_text("images/default/Containerfile")))

-- ── 2 embed build.rs: the shared gate for every linux/musl headless ────────
local function buildrs_ok(b)
    return has(b, "refused:forge-image:no-plan-binary")
        and has(b, "refused:forge-image:plan-optional-in-release")
        and has(b, "rerun-if-env-changed=TILLANDSIAS_FORGE_PLAN_OPTIONAL")
        and has(b, "WARNING skip:forge-image:no-plan-binary")
        and b:match("panic!%(%s*\"refused:forge%-image:no%-plan%-binary") ~= nil
end
arm("2 tillandsias-embed build.rs panics with the named refusal, honours the opt-out with a WARNING, refuses it in a release",
    buildrs_ok(fs.read("crates/tillandsias-embed/build.rs")))
arm("2n NEGATIVE CONTROL: the pre-fix build.rs (cargo:warning only) fails arm 2",
    not buildrs_ok(base_text("crates/tillandsias-embed/build.rs")))

-- ── 3 build.sh: the opt-out is refused under --release / --ci-full ────────
local function buildsh_ok(b)
    local fn = b:match("\n_stage_router_sidecar%(%) {(.-)\n}") or ""
    return has(fn, "refused:forge-image:plan-optional-in-release")
        and has(fn, "FLAG_CI_FULL") and has(fn, "FLAG_RELEASE") and has(fn, "TILLANDSIAS_RELEASE_BUILD")
        and has(fn, "export TILLANDSIAS_FORGE_PLAN_OPTIONAL=1")
end
arm("3 build.sh refuses TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 in --release/--ci-full and carries the opt-out into compile-only cargo",
    buildsh_ok(fs.read("build.sh")))
arm("3n NEGATIVE CONTROL: the pre-fix build.sh fails arm 3", not buildsh_ok(base_text("build.sh")))

-- ── 4 build-image.sh stages the decider for the forge image ──────────────
local function buildimage_ok(b)
    -- The forge block's first command (comments skipped) runs the stager; the
    -- TILLANDSIAS_FORGE_PLAN_STAGER seam (a fixture stub) defaults to it.
    local blk = b:match('IMAGE_NAME" == "forge" %]%]; then\n(.-)\nfi\n')
    if not blk then return false end
    local cmds = {}
    for l in (blk .. "\n"):gmatch("([^\n]*)\n") do
        local t = text.trim(l)
        if t ~= "" and t:sub(1, 1) ~= "#" then cmds[#cmds + 1] = t end
    end
    return #cmds == 2 and cmds[1]:sub(1, 5) == "echo "
        and (cmds[2] == 'bash "$ROOT/scripts/build-forge-plan-bin.sh"'
             or cmds[2] == 'bash "${TILLANDSIAS_FORGE_PLAN_STAGER:-$ROOT/scripts/build-forge-plan-bin.sh}"')
end
arm("4 scripts/build-image.sh forge stages policy-bin/tillandsias-plan first", buildimage_ok(fs.read("scripts/build-image.sh")))
arm("4n NEGATIVE CONTROL: the pre-fix build-image.sh fails arm 4", not buildimage_ok(base_text("scripts/build-image.sh")))

-- ── 5 helpers carry the loud line ─────────────────────────────────────────
local LM_CALLERS = { "lemonade_opencode_config", "opencode_cloud_agents_config", "local_models_default_agent" }
local LC_CALLERS = { "install_project_discipline_hooks", "start_expert_serve_fail_soft", "write_expert_context_pack" }
local function helpers_ok(lm, lc)
    if not has(lm, "refused:no-plan-binary:${caller}") or not has(lc, "refused:no-plan-binary:${caller}") then return false end
    for _, c in ipairs(LM_CALLERS) do if not has(lm, "_lm_plan_or_refuse " .. c) then return false end end
    for _, c in ipairs(LC_CALLERS) do if not has(lc, "refuse_no_plan_binary " .. c) then return false end end
    return true
end
arm("5 lib-local-models.sh and lib-common.sh name refused:no-plan-binary:<caller> at every plan-helper caller",
    helpers_ok(fs.read("images/default/lib-local-models.sh"), fs.read("images/default/lib-common.sh")))
arm("5n NEGATIVE CONTROL: the pre-fix helpers fail arm 5",
    not helpers_ok(base_text("images/default/lib-local-models.sh"), base_text("images/default/lib-common.sh")))

-- ── 5b EVERY helper caller, found by grep, so a new one cannot slip through ─
-- Any images/default shell file that runs `script run --helper` (or the plan
-- binary's `hash`, lib-mcp-build-id.sh) must carry the loud line.
local g = proc.run({ argv = { "git", "grep", "-l", "-e", "script run --helper", "-e", "_plan\" hash sha256",
    "--", "images/default/*.sh" }, timeout_ms = 30000 })
local callers = {}
for l in (g.stdout or ""):gmatch("[^\n]+") do callers[#callers + 1] = l end
local function every_caller_loud(read)
    local quiet = {}
    for _, p in ipairs(callers) do
        if not has(read(p), "refused:no-plan-binary:") then quiet[#quiet + 1] = p end
    end
    return #quiet == 0, table.concat(quiet, ",")
end
local all_ok, quiet_now = every_caller_loud(function(p) return fs.read(p) end)
arm("5b every images/default/*.sh plan-helper caller (" .. #callers .. " found by git grep) names refused:no-plan-binary:<caller>",
    #callers >= 8 and all_ok, "count=" .. #callers .. " quiet=" .. quiet_now)
local base_ok, quiet_base = every_caller_loud(base_text)
arm("5bn NEGATIVE CONTROL: at the pre-fix base the same grep finds quiet callers",
    not base_ok and quiet_base ~= "", quiet_base)

-- ── 6 behaviour: a helper with no binary is loud, with one it is quiet ────
fs.mkdir(REL .. "/nobin")
fs.mkdir(REL .. "/withbin")
fs.write(REL .. "/withbin/tillandsias-plan", "#!/bin/bash\nexit 0\n")
fs.write(REL .. "/cfg.json", "{}\n")
proc.run({ argv = { "chmod", "+x", W .. "/withbin/tillandsias-plan" }, timeout_ms = 10000 })
local function run_helper(pathdir)
    local log = W .. "/lifecycle-" .. tostring(math.random(100000, 999999)) .. ".log"
    fs.write(REL .. "/drive.sh", '. "$1"\nlocal_models_default_agent "$2"\n')
    local r = proc.run({ argv = { SH, W .. "/drive.sh",
        ROOT .. "/images/default/lib-local-models.sh", W .. "/cfg.json" },
        env = { PATH = W .. "/" .. pathdir .. ":/usr/bin:/bin", HOME = W, TILLANDSIAS_PLAN_BIN = "", TILLANDSIAS_LIFECYCLE_LOG = log, TMPDIR = W },
        timeout_ms = 30000 })
    local l = fs.exists(log) and proc.run({ argv = { "cat", log }, timeout_ms = 5000 }).stdout or ""
    return r.code or -1, r.stderr or "", l
end
local rc, err, logged = run_helper("nobin")
arm("6 local_models_default_agent with no tillandsias-plan: refused:no-plan-binary:local_models_default_agent on stderr AND in the lifecycle log, rc 0",
    rc == 0 and has(err, "refused:no-plan-binary:local_models_default_agent")
    and has(logged, "refused:no-plan-binary:local_models_default_agent"), rc .. " " .. err .. " log=" .. logged)
rc, err, logged = run_helper("withbin")
arm("6n NEGATIVE CONTROL: with a tillandsias-plan on PATH the same call prints no refusal",
    rc == 0 and not has(err, "refused:no-plan-binary") and not has(logged, "refused:no-plan-binary"), rc .. " " .. err)

-- ── 7 behaviour: build-forge-plan-bin.sh opt-out warning and release refusal
fs.mkdir(REL .. "/tree/scripts")
fs.mkdir(REL .. "/tree/images/default/policy-bin")
for _, f in ipairs({ "scripts/build-sidecar.sh", "scripts/build-forge-plan-bin.sh", "rust-toolchain.toml" }) do
    fs.write(REL .. "/tree/" .. f, fs.read(f))
end
local function stager(extra)
    local e = { PATH = "/usr/bin:/bin", HOME = W, TILLANDSIAS_FORGE_PLAN_NO_CONTAINER = "1",
        TILLANDSIAS_FORGE_PLAN_NO_HOST_TOOLCHAIN = "1", TILLANDSIAS_SIDECAR_TARGET = "x86_64-unknown-linux-musl",
        -- proc.run MERGES env over the caller's: a compile-only gate exports
        -- TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 (run 273 went red on 7n/8n), so
        -- each arm pins both toggles and sets only the one it tests.
        TILLANDSIAS_FORGE_PLAN_OPTIONAL = "0", TILLANDSIAS_RELEASE_BUILD = "0" }
    for k, v in pairs(extra) do e[k] = v end
    local r = proc.run({ argv = { SH, W .. "/tree/scripts/build-forge-plan-bin.sh" }, cwd = W .. "/tree", env = e, timeout_ms = 60000 })
    return r.code or -1, (r.stdout or "") .. (r.stderr or "")
end
local o
rc, o = stager({ TILLANDSIAS_FORGE_PLAN_OPTIONAL = "1" })
arm("7 the honoured opt-out prints a WARNING naming TILLANDSIAS_FORGE_PLAN_OPTIONAL, the missing decider and the disabled helpers (exit 0)",
    rc == 0 and has(o, "WARNING: TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 honoured") and has(o, "no bash-policy decider")
    and has(o, "helper is disabled"), rc .. " " .. o)
rc, o = stager({})
arm("7n NEGATIVE CONTROL: without the opt-out there is no WARNING, only the refusal (exit 6)",
    rc == 6 and not has(o, "WARNING:") and has(o, "refused:forge-plan-bin:no-musl-toolchain"), rc .. " " .. o)
rc, o = stager({ TILLANDSIAS_FORGE_PLAN_OPTIONAL = "1", TILLANDSIAS_RELEASE_BUILD = "1" })
arm("8 the opt-out in a release build is refused:forge-image:plan-optional-in-release (exit 6)",
    rc == 6 and has(o, "refused:forge-image:plan-optional-in-release") and not has(o, "WARNING:"), rc .. " " .. o)
rc, o = stager({ TILLANDSIAS_RELEASE_BUILD = "1" })
arm("8n NEGATIVE CONTROL: a release build without the opt-out refuses on the toolchain, not on the opt-out",
    rc == 6 and not has(o, "plan-optional-in-release") and has(o, "refused:forge-plan-bin:no-musl-toolchain"), rc .. " " .. o)


-- ── 9 the files staged under images/ are all ignored (land run 268) ─────────
-- A staged file left untracked and NOT ignored makes hash-image-sources.lua
-- refuse "untracked image source files" for every later landing candidate.
-- A scratch checkout carries this tree's .gitignore, the stager's three
-- outputs are written, and `git status --porcelain images/` must be empty.
local function staged_porcelain(tag, ignore)
    local d = REL .. "/ign-" .. tag
    fs.mkdir(d .. "/images/default/policy-bin")
    fs.write(d .. "/.gitignore", ignore)
    fs.write(d .. "/images/default/policy-bin/README", "tracked\n")
    local g = function(...) return proc.run({ argv = { "git", "-C", W .. "/ign-" .. tag, ... }, timeout_ms = 30000 }) end
    g("init", "-q", "-b", "main")
    g("-c", "user.email=f@example.invalid", "-c", "user.name=f", "-c", "commit.gpgsign=false", "add", "-A")
    g("-c", "user.email=f@example.invalid", "-c", "user.name=f", "-c", "commit.gpgsign=false", "commit", "-qm", "base")
    for _, f in ipairs({ "tillandsias-plan", ".stamp", "source-commit" }) do
        fs.write(d .. "/images/default/policy-bin/" .. f, "staged\n")
    end
    return text.trim(g("status", "--porcelain", "images/").stdout or "")
end
local IGN = fs.read(".gitignore"):gsub("\r\n", "\n")
local p = staged_porcelain("real", IGN)
arm("9 policy-bin/tillandsias-plan, .stamp and source-commit are ignored: porcelain images/ empty", p == "", p)
local IGN_N, hits = IGN:gsub("\nimages/default/policy%-bin/source%-commit\n", "\n")
p = staged_porcelain("mutant", IGN_N)
arm("9n NEGATIVE CONTROL: without the source-commit ignore line the file is left untracked",
    hits == 1 and p == "?? images/default/policy-bin/source-commit", p)

proc.run({ argv = { "rm", "-rf", W }, timeout_ms = 30000 })
if #failed > 0 then verdict.emit("refused:" .. NAME .. ":" .. #failed .. "-of-" .. total, 1) end
verdict.emit("ok:" .. NAME .. ":" .. total, 0)
