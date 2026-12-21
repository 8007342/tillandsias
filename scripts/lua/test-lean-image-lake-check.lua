-- @trace order:2998-96qj, spec:local-web-preview
-- @env TILLANDSIAS_TEST_LEAN_IMAGE PATH HOME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
--
-- test-lean-image-lake-check.lua — `lake check` runs inside the tillandsias-lean
-- image, confined exactly as the host confines it. `lake check` builds the
-- project in a bubblewrap sandbox, which makes its own namespaces inside ours.
--
-- The confinement flags are read from toolchain_exec.rs build_exec_args, so a
-- pass here is a pass with what a forge really gets. The project's .lake is the
-- link into the project cache that lean-setup.lua makes, as in a forge.
--   1 FLAGS    the host's confinement flags were found in the source
--   2 BWRAP    bwrap is in the image
--   3 BUILD    a small project builds (control: the image and volumes work)
--   4 CHECK    `lake check` accepts it, exit 0
--   5 AXIOM    `lake check` refuses a project that proves False with an axiom
--   6 WRAP     COMPARATOR_BWRAP names the image's wrapper, /run/user exists, and the
--              wrapper runs Lake's sandbox options (with --proc /proc) confined as the host does
-- When 4 fails, note: lines name the sandbox step that the container refuses.
--
-- Usage: TILLANDSIAS_TEST_LEAN_IMAGE=<tag> tillandsias-plan script run \
--            scripts/lua/test-lean-image-lake-check.lua
--        (without it: the newest versioned localhost/tillandsias-lean image)
-- Verdict: ok:lean-image-lake-check:<n> arms | violation:...
--          could-not-run:... without podman or the image

local NAME = "lean-image-lake-check"
local fixture = require "common.fixture"
local T = fixture.new(NAME)
local REPO = "localhost/tillandsias-lean"
local function note(s) out.line("note: " .. s) end
local function podman(argv, ms)
    local a = { "podman" }
    for _, v in ipairs(argv) do a[#a + 1] = v end
    return proc.run{ argv = a, timeout_ms = ms or 60000 }
end

local img = env.get("TILLANDSIAS_TEST_LEAN_IMAGE") or ""
if img == "" then
    for _, t in ipairs(text.lines(podman({ "images", "--filter", "reference=" .. REPO, "--format", "{{.Tag}}" }).stdout or "")) do
        if t:match("^v%d") then img = REPO .. ":" .. t; break end
    end
end
if img == "" or podman({ "image", "exists", img }).code ~= 0 then
    verdict.could_not_run(NAME, "no podman, or no versioned " .. REPO .. " image (the first `lean` in a forge builds it)")
end

local body = (fs.read("crates/tillandsias-headless/src/toolchain_exec.rs") or ""):match("fn build_exec_args%(.-\n}\n") or ""
local flags, seen = {}, ""
for f in body:gmatch('"(%-%-[%w-]+=[%w-=,]+)"%.into%(%)') do flags[#flags + 1] = f; seen = seen .. f .. " " end
T:arm("1 FLAGS the host's confinement flags are known",
    seen:find("--cap-drop=ALL", 1, true) ~= nil and seen:find("--security-opt=no-new-privileges", 1, true) ~= nil
        and seen:find("--userns=keep-id", 1, true) ~= nil, seen)

local id = "lean-check-" .. tostring(math.random(100000, 999999)) .. "-" .. tostring(os.time())
local SRC, CACHE = id .. "-src", id .. "-cache"
local HOME = "/home/forge/.cache/tillandsias-project"
local function session(script, extra)
    local a = { "run", "--rm", "--network=none", "--memory=3072m" }
    for _, f in ipairs(flags) do a[#a + 1] = f end
    for _, f in ipairs(extra or {}) do a[#a + 1] = f end
    for _, v in ipairs({ "--mount", "type=volume,source=" .. SRC .. ",target=/home/forge/src",
        "--mount", "type=volume,source=" .. CACHE .. ",target=" .. HOME,
        "--env", "ELAN_HOME=" .. HOME .. "/lean/elan", "--env", "TILLANDSIAS_LEAN_LAKE_DIR=" .. HOME .. "/lean/lake",
        "--env", "MATHLIB_CACHE_DIR=" .. HOME .. "/lean/mathlib", img, "bash", "-c", script }) do a[#a + 1] = v end
    local r = podman(a, 600000)
    return r, (r.stdout or "") .. (r.stderr or "")
end

podman({ "volume", "create", SRC }); podman({ "volume", "create", CACHE })
local function finish()
    podman({ "volume", "rm", "-f", SRC, CACHE })
    T:finish{}
end

local r, said = session("command -v bwrap && bwrap --version")
T:arm("2 BWRAP bwrap is in the image", r.code == 0, said)

-- Lake asks bwrap for a fresh /proc, which the host's confinement refuses; the image
-- names a wrapper that binds the container /proc instead, and makes /run/user.
r, said = session('test "$COMPARATOR_BWRAP" = /usr/local/bin/lake-bwrap && test -d /run/user'
    .. ' && "$COMPARATOR_BWRAP" --ro-bind / / --dev /dev --proc /proc --tmpfs /run/user --unshare-all'
    .. ' --die-with-parent --cap-drop ALL --new-session -- true')
T:arm("6 WRAP the image's bwrap wrapper runs Lake's own sandbox options in the host's confinement", r.code == 0, said)

local PROJECT = [==[
set -e
mkdir -p ~/src/%s && cd ~/src/%s
printf 'leanprover/lean4:v4.37.1\n' > lean-toolchain
printf 'name = "demo"\ndefaultTargets = ["Demo"]\n[[lean_lib]]\nname = "Demo"\n' > lakefile.toml
printf '%%s\n' '%s' > Demo.lean
tillandsias-lean lake build
ls -ld .lake lake-manifest.json
]==]
r, said = session(PROJECT:format("good", "good", "theorem two : 1 + 1 = 2 := rfl"))
T:arm("3 BUILD a small project builds", r.code == 0, said)
local built = r.code == 0

r, said = session("cd ~/src/good && tillandsias-lean lake check")
T:arm("4 CHECK lake check accepts it in the host's confinement", built and r.code == 0, "rc=" .. tostring(r.code) .. " " .. said)
if r.code ~= 0 then
    local base = "bwrap --ro-bind / / "
    for _, p in ipairs({
        { "user namespace", base .. "--unshare-user true" },
        { "all namespaces", base .. "--unshare-all true" },
        { "own /dev", base .. "--dev /dev --unshare-all true" },
        { "own /proc", base .. "--proc /proc --unshare-all true" },
        { "tmpfs over /home", base .. "--tmpfs /home --unshare-all true" },
        { ".lake target visible with the project bound alone",
            base .. "--tmpfs /home --bind ~/src/good ~/src/good --unshare-all ls ~/src/good/.lake/" },
    }) do
        local pr, po = session(p[2])
        note(p[1] .. ": rc=" .. tostring(pr.code) .. " " .. po:gsub("%s+", " "):sub(1, 200))
    end
    local pr, po = session("cd ~/src/good && tillandsias-lean lake check", { "--security-opt=unmask=/proc/*" })
    note("lake check with /proc unmasked (a measurement, not a proposal): rc=" .. tostring(pr.code) .. " " .. po:gsub("%s+", " "):sub(1, 300))
end

session(PROJECT:format("bad", "bad", "axiom cheat : False\ntheorem wrong : 1 = 2 := cheat.elim"))
r, said = session("cd ~/src/bad && tillandsias-lean lake check")
T:arm("5 AXIOM lake check refuses a proof from an added axiom", r.code == 1 and said:find("cheat", 1, true) ~= nil,
    "rc=" .. tostring(r.code) .. " " .. said)
finish()
