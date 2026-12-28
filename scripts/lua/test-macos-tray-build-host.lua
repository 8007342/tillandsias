#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:macos-tray-build-and-release, order:3095-ce5n
--
-- test-macos-tray-build-host.lua — the macOS tray builds on an Intel Mac and
-- is still arm64. GitHub's hosted arm64 Macs had no capacity for four cuts, so
-- release.yml builds on macos-15-intel. The host gate runs for real
-- (`build-macos-tray.sh --check-host`) with stub tools first on PATH.
--
--   1 an x86_64 Mac is accepted, targets aarch64-apple-darwin, pins the aarch64 sidecar
--   2 an arm64 Mac gets the same target and sidecar
--   3 any other machine is refused, naming it
--   4 a missing aarch64-apple-darwin target is refused, with the command that adds it
--   5 build-sidecar.sh honours the pin on an x86_64 host; without it, x86_64 is derived
--   6 SOURCE: the tray is built with --target, read from that target's directory,
--     and refused unless lipo says arm64
--   7 SOURCE: the release job runs on Intel, adds the target, checks the arch, and
--     never executes the app
--   8 SOURCE: the release job takes zig from a version- and sha256-pinned
--     download, checked before it is unpacked, and never through brew (3114-fhqp)
-- NOT COVERED: a real build on Intel hardware; the next cut's macOS job is that.
--
-- Usage: tillandsias-plan script run scripts/lua/test-macos-tray-build-host.lua
-- Verdict: ok:macos-tray-build-host:8 arms | violation:macos-tray-build-host:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("macos-tray-build-host")
local SH = fixture.posix_shell()
local BUILD, SIDECAR = "scripts/build-macos-tray.sh", "scripts/build-sidecar.sh"
local has = text.contains

local pin
for _, l in ipairs(text.lines(fs.read("rust-toolchain.toml"))) do
    pin = pin or l:match('^channel *= *"([^"]*)"')
end

local function host(machine, with_target)
    local d = T:scratch()
    for _, p in ipairs{ "/scripts", "/bin", "/home", "/sys/lib/rustlib/other" } do fs.mkdir(d.rel .. p) end
    for _, f in ipairs{ BUILD, SIDECAR, "scripts/lib-build-version.sh", "rust-toolchain.toml", "VERSION" } do
        fs.write(d.rel .. "/" .. f, fs.read(f))
    end
    if with_target then fs.mkdir(d.rel .. "/sys/lib/rustlib/aarch64-apple-darwin") end
    local function stub(name, body)
        fs.write(d.rel .. "/bin/" .. name, "#!/bin/sh\n" .. body .. "\n")
        T:run{ "chmod", "+x", d.abs .. "/bin/" .. name, timeout_ms = 10000 }
    end
    stub("uname", 'case "$1" in -s) echo Darwin ;; *) echo ' .. machine .. " ;; esac")
    stub("rustc", 'case "$1" in --print) echo "' .. d.abs .. '/sys" ;; *) echo "rustc ' .. tostring(pin) .. ' (stub)" ;; esac')
    stub("brew", "exit 1")
    for _, n in ipairs{ "cargo", "codesign", "lipo", "shasum", "zig", "cargo-zigbuild" } do
        stub(n, 'echo "' .. n .. ' $*" >> "' .. d.abs .. '/ran"')
    end
    return d
end
local function run(d, script, arg, extra)
    local e = { PATH = d.abs .. "/bin:" .. env.get("PATH"), HOME = d.abs .. "/home" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = proc.run{ argv = { SH, d.abs .. "/" .. script, arg }, cwd = d.abs, timeout_ms = 60000, env = e }
    return r.code, text.trim(r.stdout or ""), text.trim(r.stderr or "")
end
local function verdict(m)
    return "ok:build-macos-tray-host:host=" .. m .. ":target=aarch64-apple-darwin:sidecar=aarch64-unknown-linux-musl"
end

for i, m in ipairs{ "x86_64", "arm64" } do
    local d = host(m, true)
    local c, o, e = run(d, BUILD, "--check-host")
    T:arm(i .. " a " .. m .. " Mac is accepted and builds arm64 with the aarch64 sidecar",
        c == 0 and has(o, verdict(m)) and not fs.exists(d.rel .. "/ran"), tostring(c) .. " [" .. o .. "] [" .. e .. "]")
end
local c, o, e = run(host("riscv64", true), BUILD, "--check-host")
T:arm("3 any other machine is refused, naming it", c == 1 and has(e, "got riscv64"), tostring(c) .. " [" .. o .. "] [" .. e .. "]")
c, o, e = run(host("x86_64", false), BUILD, "--check-host")
T:arm("4 a missing target is refused with the command that adds it",
    c == 1 and has(e, "rustup target add aarch64-apple-darwin"), tostring(c) .. " [" .. o .. "] [" .. e .. "]")

local d = host("x86_64", true)
local pc, po, pe = run(d, SIDECAR, "--print-target", { TILLANDSIAS_SIDECAR_TARGET = "aarch64-unknown-linux-musl" })
local uc, uo = run(d, SIDECAR, "--print-target", { TILLANDSIAS_SIDECAR_TARGET = "" })
T:arm("5 the sidecar pin wins on an x86_64 host, and is needed there",
    pc == 0 and po == "aarch64-unknown-linux-musl" and uc == 0 and uo == "x86_64-unknown-linux-musl",
    tostring(pc) .. " [" .. po .. "] [" .. pe .. "] unpinned [" .. uo .. "]")

local src = fs.read(BUILD)
T:arm("6 the tray is built for, read from and checked as arm64",
    has(src, 'cargo build --release -p tillandsias-macos-tray --target "$TRAY_TARGET"')
    and has(src, 'BIN_PATH="$ROOT/target/$TRAY_TARGET/release/tillandsias-tray"')
    and has(src, '[[ "$BIN_ARCHS" == "arm64" ]] || die') and has(src, 'TRAY_TARGET="aarch64-apple-darwin"'), "see " .. BUILD)

local job, inside = {}, false
for _, l in ipairs(text.lines(fs.read(".github/workflows/release.yml"))) do
    if l:match("^  [%w-]+:%s*$") then inside = l:match("^  macos%-release:") ~= nil end
    if inside then job[#job + 1] = l end
end
local executes = false
for _, l in ipairs(job) do
    if l:match("^%s*%S*Contents/MacOS/tillandsias%-tray") or l:match("^%s*open ") then executes = true end
end
job = table.concat(job, "\n")
T:arm("7 the release job is Intel-hosted, adds the target, checks the arch and never runs the app",
    has(job, "runs-on: macos-15-intel") and has(job, "rustup target add aarch64-apple-darwin ")
    and has(job, 'test "$(lipo -archs dist/Tillandsias.app/Contents/MacOS/tillandsias-tray)" = arm64') and not executes,
    "executes=" .. tostring(executes))

-- Homebrew has no Intel bottle for zig: brew compiled it and cmake for 75 min.
local function zig_pinned(j)
    local check, unpack = j:find("shasum -a 256 -c -", 1, true), j:find("tar -xJf", 1, true)
    return j:find('ZIG_VERSION: "%d+%.%d+%.%d+"') ~= nil
        and #(j:match("ZIG_SHA256: (%x+)%s") or "") == 64
        and has(j, "https://ziglang.org/download/${ZIG_VERSION}/")
        and check ~= nil and unpack ~= nil and check < unpack
        and not j:find("\n%s*brew install[^\n]*zig")
end
T:arm("8 the release job installs a sha256-pinned zig and never compiles it through brew",
    zig_pinned(job) and not zig_pinned(job .. "\n          brew install zig")
    and not zig_pinned((job:gsub("shasum %-a 256 %-c %-", "true"))), "see the macos-release job")

T:finish()
