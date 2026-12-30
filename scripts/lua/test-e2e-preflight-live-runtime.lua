#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:meta-orchestration, order:442, order:723-fndi, order:769-g2wr, order:1186-w3ph, order:1202-jpzy, order:2376-dcir, order:2903-3qtg
--
-- test-e2e-preflight-live-runtime.lua — scripts/lua/e2e-preflight.lua must never say
-- `eligible` over a live forge it did not start: the gate's first step wipes the host's
-- Tillandsias runtime.
--
-- OFFLINE, AND ALL THREE PLATFORMS ON ANY HOST: stub uname, podman, lsof, sysctl and
-- wsl.exe lead PATH, and the stub podman logs its calls. The Darwin branch was only
-- ever tested on a Mac and the Windows branch nowhere; a stub lsof shows what the
-- branch does with lsof's answer, not that a real VM holds its image, which the
-- real-lsof arms at the end ask on a Mac.
--
-- Verdict: ok:e2e-preflight-live-runtime:<n> | violation:e2e-preflight-live-runtime:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("e2e-preflight-live-runtime")
local ROOT = fixture.repo_root()
local SUBJECT = "scripts/lua/e2e-preflight.lua"
if not fs.exists(SUBJECT) then T:refuse("no-subject", SUBJECT .. " is missing") end
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:e2e-preflight-live-runtime:no-plan-binary", 3) end
local PATH = env.get("PATH") or "/usr/bin:/bin"
local SKIP, ELIG = "skip:live-runtime-present", "eligible"
local FORGE = "tillandsias-tillandsias-forge"

-- world(opts): a PATH of stubs over the real one, and a runtime directory.
--   os      what uname says          names    what podman ps lists
--   info    podman info's exit code  ps       podman ps's exit code
--   lsof    lsof's exit code (absent: no stub)   hv  kern.hv_support   wsl  add wsl.exe
local function world(opts)
    local d = T:scratch()
    fs.mkdir(d.rel .. "/bin"); fs.mkdir(d.rel .. "/run")
    local function stub(name, body)
        fs.write(d.rel .. "/bin/" .. name, "#!/bin/sh\n" .. body .. "\n")
        T:must{ "chmod", "+x", d.abs .. "/bin/" .. name }
    end
    stub("uname", "echo " .. (opts.os or "Linux"))
    stub("podman", "echo \"$1\" >>'" .. d.abs .. "/calls'\ncase \"$1\" in\n  info) exit " .. (opts.info or 0) .. " ;;\n"
        .. "  ps) printf '%s' '" .. (opts.names or "") .. "'; exit " .. (opts.ps or 0) .. " ;;\nesac")
    if opts.lsof then stub("lsof", "exit " .. opts.lsof) end
    stub("sysctl", "echo " .. (opts.hv or 1))
    if opts.wsl ~= false then stub("wsl.exe", "exit 0") end
    fs.write(d.rel .. "/rootfs.img", "x\n")
    d.env = { PATH = d.abs .. "/bin:" .. PATH, XDG_RUNTIME_DIR = d.abs .. "/run", TILLANDSIAS_VZ_IMAGE_OVERRIDE = d.abs .. "/rootfs.img" }
    return d
end
local function ask(d, extra, mode)
    local e = {}
    for k, v in pairs(d.env) do e[k] = v end
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PB, "script", "run", "--helper", SUBJECT, "--", mode or "eligibility", cwd = ROOT, env = e,
        env_unset = { "TILLANDSIAS_DESTRUCTIVE_RESET_OK", "TILLANDSIAS_SMOKE_LOCK_ROOT", "TILLANDSIAS_SMOKE_LOCK_NAME" } }
    return r.stdout or "", r.code, r.stderr or ""
end
local function says(name, want, d, extra)
    local o, code, e = ask(d, extra)
    T:arm(name, o == want .. "\n" and code == 0, "'" .. o .. "' rc=" .. tostring(code) .. " " .. e)
end
local function calls(d, what)
    local n = 0
    if fs.exists(d.rel .. "/calls") then for l in fs.read(d.rel .. "/calls"):gmatch("[^\n]+") do if l == what then n = n + 1 end end end
    return n
end

-- ── Linux ───────────────────────────────────────────────────────────────────
local live = world{ names = FORGE .. "\ncontainer-other\n" }
says("linux: a live forge is refused", SKIP, live)
T:arm("linux: one podman info per invocation (1202-jpzy)", calls(live, "info") == 1, calls(live, "info"))
says("linux: a shared stack is refused", SKIP, world{ names = "nginx\ntillandsias-git-mirror\ntillandsias-vault\n" })
says("linux: a git service is refused by name", SKIP, world{ names = "my-Git-Service\n" })
says("linux: unrelated containers are eligible", ELIG, world{ names = "some-other-container\nnot-tillandsias-forge\n" })
says("linux: no containers is eligible", ELIG, world{})
says("linux: the operator override clears a live forge", ELIG, world{ names = FORGE }, { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "1" })
says("linux: an override that is not 1 clears nothing", SKIP, world{ names = FORGE }, { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "yes" })
says("linux: only dev containers are eligible (769-g2wr)", ELIG, world{ names = "tillandsias-dev-inference\ntillandsias-dev-proxy\n" })
says("linux: a dev container beside a live forge is refused", SKIP, world{ names = "tillandsias-dev-inference\n" .. FORGE })
says("linux: a listing that fails counts as live", SKIP, world{ ps = 1 })
says("linux: podman info failing is its own verdict", "skip:podman-not-functional", world{ info = 1, names = FORGE })
says("linux: the override does not clear a broken podman", "skip:podman-not-functional", world{ info = 1 }, { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "1" })

-- ── the runtime directory and the smoke lock, on each platform ──────────────
for _, os_name in ipairs({ "Linux", "Darwin", "MINGW64_NT-10.0" }) do
    local d = world{ os = os_name, lsof = 1 }
    says(os_name .. ": nothing live is eligible", ELIG, d)
    says(os_name .. ": an XDG_RUNTIME_DIR that is not there", "skip:no-podman-user-session", d, { XDG_RUNTIME_DIR = d.abs .. "/absent" })
    -- No flock on PATH: the lock is a directory. A stub flock: its exit code decides.
    fs.write(d.rel .. "/bin/flock", "#!/bin/sh\nexit 1\n")
    T:must{ "chmod", "+x", d.abs .. "/bin/flock" }
    says(os_name .. ": a held smoke lock is refused, override or not", "skip:smoke-lock-held", d, { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "1" })
    fs.write(d.rel .. "/bin/flock", "#!/bin/sh\nexit 66\n")
    T:must{ "chmod", "+x", d.abs .. "/bin/flock" }
    local o, code = ask(d)
    T:arm(os_name .. ": a lock that cannot be read gives no verdict", o == "" and code == 1, o .. " rc=" .. tostring(code))
end

-- ── Darwin ──────────────────────────────────────────────────────────────────
local held = world{ os = "Darwin", lsof = 0, names = "" }
says("darwin: a held VM image is refused", SKIP, held)
says("darwin: the operator override clears it", ELIG, held, { TILLANDSIAS_DESTRUCTIVE_RESET_OK = "1" })
says("darwin: no VM image is no guest", ELIG, held, { TILLANDSIAS_VZ_IMAGE_OVERRIDE = held.abs .. "/absent.img" })
local mac = world{ os = "Darwin", lsof = 1, names = FORGE }
says("darwin: containers say nothing about the guest", ELIG, mac)
T:arm("darwin: podman is never asked (723-fndi)", calls(mac, "info") + calls(mac, "ps") == 0, calls(mac, "info") + calls(mac, "ps"))
says("darwin: no hypervisor", "skip:no-macos-hypervisor", world{ os = "Darwin", lsof = 1, hv = 0 })

-- ── Windows ─────────────────────────────────────────────────────────────────
says("windows: a live forge is refused", SKIP, world{ os = "MINGW64_NT-10.0", names = FORGE })
says("windows: a host podman that does not answer is no runtime (1186-w3ph)", ELIG, world{ os = "MSYS_NT-10.0", info = 1, names = FORGE })
if not fixture.which("wsl.exe", PATH) then
    says("windows: no wsl.exe", "skip:no-wsl", world{ os = "CYGWIN_NT-10.0", wsl = false })
end

-- ── tools that are not there ────────────────────────────────────────────────
-- A PATH holding only what the probe needs, so a missing tool is really missing.
local function bare(os_name, without)
    local d = world{ os = os_name, names = FORGE }
    for _, t in ipairs({ "sh", "bash", "test", "mkdir", "id", "git", "cygpath" }) do
        local p = fixture.which(t, PATH)
        if p then T:must{ "ln", "-s", p, d.abs .. "/bin/" .. t } end
    end
    for _, t in ipairs(without) do T:must{ "rm", "-f", d.abs .. "/bin/" .. t } end
    d.env.PATH = d.abs .. "/bin"
    return d
end
says("linux: no podman on PATH", "skip:no-podman-binary", bare("Linux", { "podman" }))
local nolock = bare("Linux", {})
says("linux: without flock, no lock directory is free", SKIP, nolock)
fs.mkdir(nolock.rel .. "/run/tillandsias-locks/build-install-smoke-e2e.lockdir")
says("linux: without flock, a lock directory is held", "skip:smoke-lock-held", nolock)
local o, code = ask(bare("Darwin", {}))
T:arm("darwin: an image and no lsof gives no verdict, never eligible", o == "" and code == 1, o .. " rc=" .. tostring(code))
o, code = ask(bare("Linux", { "uname" }))
T:arm("no uname gives no verdict", o == "" and code == 1, o .. " rc=" .. tostring(code))

-- ── a real flock, held by another process ───────────────────────────────────
if fixture.which("flock", PATH) then
    local d = world{}
    fs.mkdir(d.rel .. "/run/tillandsias-locks")
    local lock = d.abs .. "/run/tillandsias-locks/build-install-smoke-e2e.lock"
    local h = proc.spawn({ argv = { "flock", lock, "sleep", "60" }, timeout_ms = 90000 })
    local taken = false
    for _ = 1, 100 do
        if proc.run({ argv = { "flock", "-n", lock, "true" }, timeout_ms = 5000 }).code == 1 then taken = true; break end
        proc.run({ argv = { "sleep", "0.1" }, timeout_ms = 5000 })
    end
    if T:arm("a real holder took the lock", taken, "not within 10 s") then says("a real flock holder is seen", "skip:smoke-lock-held", d) end
    h:kill()
end

-- ── a Mac's own lsof ────────────────────────────────────────────────────────
if text.trim(proc.run({ argv = { "uname", "-s" }, timeout_ms = 5000 }).stdout or "") == "Darwin" then
    local d = world{ os = "Darwin" }
    says("real lsof: an image nobody holds is eligible", ELIG, d)
    local h = proc.spawn({ argv = { "tail", "-f", d.abs .. "/rootfs.img" }, timeout_ms = 60000 })
    proc.run({ argv = { "sleep", "1" }, timeout_ms = 5000 })
    says("real lsof: a held image is refused", SKIP, d)
    h:kill()
    says("real lsof: a released image is eligible again", ELIG, d)
end

-- ── the modes ───────────────────────────────────────────────────────────────
o, code = ask(world{}, nil, "eligible")
T:arm("an unknown mode gives no verdict", o == "" and code == 1, o .. " rc=" .. tostring(code))
o, code = ask(world{}, nil, "record")
local dir = o:match("\n(target/build%-install%-smoke%-e2e/%d+T%d+Z)\n$")
T:arm("record prints the host, the verdict and its directory", code == 0 and dir and o:find("^host_kind=linux host_branch=linux%-next\n%x+\n")
    and o:find("\neligible\ntarget/", 1, true), o)
if dir then
    T:arm("record keeps the verdict in its directory", fs.exists(dir .. "/00-e2e-eligibility.txt") and fs.read(dir .. "/00-e2e-eligibility.txt") == ELIG .. "\n", dir)
    T:must{ "rm", "-rf", ROOT .. "/" .. dir }
end
T:finish()
