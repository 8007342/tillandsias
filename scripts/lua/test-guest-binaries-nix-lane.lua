#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:790-mbk9, order:1022-y7kc, order:934-7jd4, order:1238-b825, spec:ci-release
--
-- test-guest-binaries-nix-lane.lua — hermetic scenarios for 790-mbk9: build-guest-binaries.sh's
-- nix lane must test CAPABILITY, not presence, and route through scripts/nix-toolbox.sh so a
-- daemonless host uses the rung that works instead of a doomed bare `nix build`. Ported from
-- scripts/test-guest-binaries-nix-lane.sh; same scenarios, same names, same order.
--
-- WHAT THIS COVERS. Every scenario runs the REAL build-guest-binaries.sh inside a sandbox
-- ROOT (a COPY in kit scratch, never a link into the checkout: the script writes
-- target-guest/ under its own root) with stub nix-toolbox, nix, cargo and aarch64 linker that
-- record their argv. The assertions are about ROUTING, not the produced ELF.
--
-- "NO LINKER" IS A PROPERTY OF THE SANDBOX, NEVER OF THE HOST (1022-y7kc). Scenario 4b runs
-- with a PATH that mirrors the host's by symlink, minus exactly the two names the preflight
-- probes (aarch64-linux-musl-gcc, clang); deleting a stub alone would let the host's clang
-- answer, which is how 4b once passed on yoga and failed on macuahuitl.
--
-- Usage: tillandsias-plan script run scripts/lua/test-guest-binaries-nix-lane.lua
-- Verdict: ok:guest-binaries-nix-lane-fixture:<n>
--        | violation:guest-binaries-nix-lane-fixture:<failed>  (after a "failed: <names>" line)

local fixture = require "common.fixture"
local T = fixture.new("guest-binaries-nix-lane-fixture")
local ROOT = fixture.repo_root()
local BASH = fixture.which("bash")
local HOSTPATH = env.get("PATH") or "/usr/bin:/bin"
local TD = T:scratch("work")

local passed, failed = 0, {}
local function note_ok(n) out.line("ok: " .. n); passed = passed + 1 end
local function note_fail(n, d) out.line("FAIL: " .. n .. " — " .. d); failed[#failed + 1] = n end
-- fs.read raises on a missing file; an absent argv log means "never called".
local function read(rel) if not fs.exists(rel) then return "" end; return fs.read(rel) or "" end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- make_sandbox(name, ensure_out, ensure_rc, args_out, nixmode) -> { rel, abs }
local function make_sandbox(name, ensure_out, ensure_rc, args_out, nixmode)
    local sb = { rel = TD.rel .. "/" .. name, abs = TD.abs .. "/" .. name }
    fs.mkdir(sb.rel .. "/scripts"); fs.mkdir(sb.rel .. "/bin")
    T:must{ "cp", ROOT .. "/scripts/build-guest-binaries.sh", sb.abs .. "/scripts/" }
    -- sourced since 1238-b825; a copy without it dies at line 19 and every arm reads red
    T:must{ "cp", ROOT .. "/scripts/lib-build-version.sh", sb.abs .. "/scripts/" }
    fs.write(sb.rel .. "/VERSION", "0.0.0\n")

    local tb = { "#!/usr/bin/env bash", 'case "${1:-ensure}" in',
        "  ensure) printf '%s\\n' " .. q(ensure_out) .. "; exit " .. ensure_rc .. " ;;" }
    if args_out ~= "" then
        tb[#tb + 1] = "  nix-args) printf '%s\\n' " .. q(args_out) .. "; exit 0 ;;"
    else
        tb[#tb + 1] = '  nix-args) echo "blocked:nix-toolbox:toolbox" >&2; exit 1 ;;'
    end
    tb[#tb + 1] = "esac"
    fs.write(sb.rel .. "/scripts/nix-toolbox.sh", table.concat(tb, "\n") .. "\n")

    -- Stub nix: records argv, honours --out-link, and in daemonlessnix mode refuses unless
    -- a --store argument routed it away from the dead daemon.
    local nx = { "#!/usr/bin/env bash", 'printf "%s\\n" "$*" >> "' .. sb.abs .. '/nix-argv.log"' }
    if nixmode == "daemonlessnix" then
        nx[#nx + 1] = 'case "$*" in'
        nx[#nx + 1] = "  *--store*) : ;;"
        nx[#nx + 1] = "  *) echo \"error: cannot connect to socket at '/nix/var/nix/daemon-socket/socket': Connection refused\" >&2; exit 1 ;;"
        nx[#nx + 1] = "esac"
    end
    for _, l in ipairs{ 'link=""; store=""', "while [ $# -gt 0 ]; do", '  if [ "$1" = "--out-link" ]; then link="$2"; fi',
            '  if [ "$1" = "--store" ]; then store="$2"; fi', "  shift", "done", '[ -n "$link" ] || exit 0' } do
        nx[#nx + 1] = l
    end
    if nixmode == "danglingonly" then
        -- builds "succeed" but produce no bytes anywhere: the negative control for scenario 6
        nx[#nx + 1] = 'ln -sfn "/nix/store/deadbeef-absent" "$link"'
    elseif nixmode == "chrootstore" then
        -- the MEASURED chroot shape: the link names the LOGICAL path, the bytes live under <store>
        nx[#nx + 1] = 'logical="/nix/store/deadbeef-$(basename "$link")"'
        nx[#nx + 1] = 'mkdir -p "$store$logical/bin"'
        nx[#nx + 1] = 'printf "stub\\n" > "$store$logical/bin/tillandsias"'
        nx[#nx + 1] = 'chmod +x "$store$logical/bin/tillandsias"'
        nx[#nx + 1] = 'ln -sfn "$logical" "$link"'
    else
        nx[#nx + 1] = 'mkdir -p "$link/bin"'
        nx[#nx + 1] = 'printf "stub\\n" > "$link/bin/tillandsias"'
        nx[#nx + 1] = 'chmod +x "$link/bin/tillandsias"'
    end
    fs.write(sb.rel .. "/bin/nix", table.concat(nx, "\n") .. "\n")
    fs.write(sb.rel .. "/bin/cargo", '#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "' .. sb.abs .. '/cargo-argv.log"\nexit 1\n')
    -- 1022-y7kc cause 3: stub the aarch64 musl linker so the arms test the script, not the host
    fs.write(sb.rel .. "/bin/aarch64-linux-musl-gcc", '#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "' .. sb.abs .. '/linker-argv.log"\nexit 0\n')
    T:must{ "chmod", "+x", sb.abs .. "/scripts/nix-toolbox.sh", sb.abs .. "/bin/nix", sb.abs .. "/bin/cargo",
        sb.abs .. "/bin/aarch64-linux-musl-gcc" }
    return sb
end

local function run_sandbox(sb, path)
    local r = T:run{ BASH, sb.abs .. "/scripts/build-guest-binaries.sh", cwd = sb.abs, timeout_ms = 120000,
        env = { PATH = path or (sb.abs .. "/bin:" .. HOSTPATH) } }
    return (r.stdout or "") .. (r.stderr or "")
end
local function nonempty(sb, f) return read(sb.rel .. "/" .. f) ~= "" end

-- make_linkerless_bin(sb): a bin dir mirroring PATH by symlink, minus the two names the
-- preflight probes. Done in bash: the mirror reads directories outside the repo.
local function make_linkerless_bin(sb)
    local d = sb.abs .. "/nolinker-bin"
    fs.mkdir(sb.rel .. "/nolinker-bin")
    T:must{ BASH, "-s", "--", d, stdin = [[
d="$1"; IFS=:
for dir in $PATH; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*; do
        [ -x "$f" ] && [ ! -d "$f" ] || continue
        b="${f##*/}"
        case "$b" in aarch64-linux-musl-gcc | clang) continue ;; esac
        [ -e "$d/$b" ] || ln -s "$f" "$d/$b" 2>/dev/null || true
    done
done
]], env = { PATH = HOSTPATH } }
    return d
end

local CHROOT_ARGS = "--extra-experimental-features\nnix-command flakes\n--store\n/tmp/fixture-store"
local DAEMON_ARGS = "--extra-experimental-features\nnix-command flakes"

-- 1. chroot rung: the --store flag must reach nix
local sb = make_sandbox("chroot", "ok:nix-toolbox:chroot", 0, CHROOT_ARGS, "daemonlessnix")
local o = run_sandbox(sb)
if has(read(sb.rel .. "/nix-argv.log"), "--store /tmp/fixture-store") then note_ok("chroot-rung-passes-store-to-nix")
else note_fail("chroot-rung-passes-store-to-nix", "nix never saw --store; argv: " .. read(sb.rel .. "/nix-argv.log")) end
if has(o, "DEGRADED to the local Cargo fallback") then note_fail("chroot-rung-does-not-degrade", "degraded despite a working chroot rung")
else note_ok("chroot-rung-does-not-degrade") end

-- 2. MUTATION CONTROL: the pre-fix bare call against the same daemonless stub must fail
local m = T:run{ sb.abs .. "/bin/nix", "build", "-L", ".#x", "--out-link", TD.abs .. "/mutcheck",
    env = { PATH = sb.abs .. "/bin:" .. HOSTPATH } }
if m.code == 0 then note_fail("mutation-bare-nix-fails-daemonless", "the stub accepted a bare call, so scenario 1 proves nothing")
else note_ok("mutation-bare-nix-fails-daemonless") end

-- 3. daemon rung: NOT diverted — no --store injected
sb = make_sandbox("daemon", "ok:nix-toolbox:daemon", 0, DAEMON_ARGS, "workingnix")
run_sandbox(sb)
local argv = read(sb.rel .. "/nix-argv.log")
if has(argv, "--store") then note_fail("daemon-rung-not-diverted", "a --store argument was injected on a daemon host")
else note_ok("daemon-rung-not-diverted") end
if has(argv, "--extra-experimental-features") then note_ok("daemon-rung-still-carries-feature-flags")
else note_fail("daemon-rung-still-carries-feature-flags", "argv: " .. argv) end

-- 4. no usable rung: named refusal, then a NAMED degradation
sb = make_sandbox("blocked", "blocked:nix-toolbox:no-nix-and-no-toolbox", 1, DAEMON_ARGS, "workingnix")
o = run_sandbox(sb)
if has(o, "nix lane UNAVAILABLE: blocked:nix-toolbox:no-nix-and-no-toolbox") then note_ok("blocked-rung-names-the-verdict")
else note_fail("blocked-rung-names-the-verdict", "output: " .. o) end
if has(o, "DEGRADED to the local Cargo fallback") then note_ok("blocked-rung-degrades-loudly-by-name")
else note_fail("blocked-rung-degrades-loudly-by-name", "the fallback was reached silently") end
if nonempty(sb, "cargo-argv.log") then note_ok("blocked-rung-actually-reaches-cargo")
else note_fail("blocked-rung-actually-reaches-cargo", "cargo was never invoked") end
if nonempty(sb, "nix-argv.log") then
    note_fail("blocked-rung-never-calls-nix", "nix was called despite no usable rung: " .. read(sb.rel .. "/nix-argv.log"))
else note_ok("blocked-rung-never-calls-nix") end

-- 4b. NO LINKER: the cargo fallback REFUSES by name, before compiling (934-7jd4)
sb = make_sandbox("nolinker", "blocked:nix-toolbox:no-nix-and-no-toolbox", 1, DAEMON_ARGS, "workingnix")
T:must{ "rm", "-f", sb.abs .. "/bin/aarch64-linux-musl-gcc" }
o = run_sandbox(sb, sb.abs .. "/bin:" .. make_linkerless_bin(sb))
if has(o, "REFUSED: the cargo fallback cannot succeed on this host") then note_ok("no-linker-refuses-by-name")
else note_fail("no-linker-refuses-by-name", "output: " .. o) end
if nonempty(sb, "cargo-argv.log") then note_fail("no-linker-compiles-nothing", "cargo ran despite no usable linker — 934-7jd4's preflight is gone")
else note_ok("no-linker-compiles-nothing") end

-- 5. toolbox rung: refused BY NAME, not silently attempted
sb = make_sandbox("toolbox", "ok:nix-toolbox:toolbox", 0, "", "workingnix")
o = run_sandbox(sb)
if has(o, "serves no host-side store arguments") then note_ok("toolbox-rung-refused-by-name")
else note_fail("toolbox-rung-refused-by-name", "output: " .. o) end
if nonempty(sb, "nix-argv.log") then note_fail("toolbox-rung-does-not-guess", "nix was invoked with unverified container paths")
else note_ok("toolbox-rung-does-not-guess") end

-- 6. chroot store: a DANGLING out-link is still staged from the store root
sb = make_sandbox("chrootstore", "ok:nix-toolbox:chroot", 0,
    "--extra-experimental-features\nnix-command flakes\n--store\n" .. TD.abs .. "/fakestore", "chrootstore")
o = run_sandbox(sb)
if fs.exists(sb.rel .. "/target-guest/tillandsias-headless-x86_64-unknown-linux-musl")
    and fs.exists(sb.rel .. "/target-guest/tillandsias-headless-aarch64-unknown-linux-musl") then
    note_ok("chroot-dangling-out-link-is-staged-from-the-store-root")
else note_fail("chroot-dangling-out-link-is-staged-from-the-store-root", "nothing staged; output: " .. o) end
if has(o, "DEGRADED to the local Cargo fallback") then
    note_fail("chroot-dangling-link-does-not-degrade", "degraded although the bytes were present in the store")
else note_ok("chroot-dangling-link-does-not-degrade") end

-- 7. NEGATIVE CONTROL for 6: a genuinely absent artifact still fails LOUD
sb = make_sandbox("emptystore", "ok:nix-toolbox:chroot", 0,
    "--extra-experimental-features\nnix-command flakes\n--store\n" .. TD.abs .. "/emptystore-root", "danglingonly")
o = run_sandbox(sb)
if has(o, "out-link does not resolve to a binary") then note_ok("missing-artifact-fails-loud-not-silently")
else note_fail("missing-artifact-fails-loud-not-silently", "output: " .. o) end

-- 8. the gate no longer trusts mere presence (executable lines only: the fix's comment quotes it)
local presence = false
for _, l in ipairs(text.lines(read("scripts/build-guest-binaries.sh"))) do
    if not l:match("^%s*#") and has(l, "command -v nix") then presence = true end
end
if presence then note_fail("gate-tests-capability-not-presence", "build_with_nix still gates on `command -v nix`")
else note_ok("gate-tests-capability-not-presence") end

T:cleanup()
if #failed > 0 then
    out.line("failed: " .. table.concat(failed, " "))
    verdict.emit("violation:guest-binaries-nix-lane-fixture:" .. #failed, 1)
end
verdict.emit("ok:guest-binaries-nix-lane-fixture:" .. passed, 0)
