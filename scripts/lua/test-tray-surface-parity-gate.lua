#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:628-r2vk
--
-- test-tray-surface-parity-gate.lua — the NEW-surface parity railguard. Ported from
-- scripts/test-tray-surface-parity-gate.sh: same cases, same lines, then a verdict line.
--
-- Pins `tillandsias-policy parity-surfaces` in both directions, hermetically: a fake repo root in
-- the fixture kit's scratch dir carries the three pinned source files and a tiny matrix, so the
-- fixture never reads the real tree and cannot go red on real-tree drift (that is the LIVE gate's
-- job, litmus step 1).
--
-- Cases:
--   A  clean fixture (all ids claimed)                          -> PASS line
--   B  NEW menu id, no claiming row                             -> MISSING ROW names it + the columns
--   C  pattern hit with no parity-surface annotation            -> UNANNOTATED SURFACE names file:line
--   D  baseline entry whose surface no longer exists            -> STALE BASELINE names it
--   E  B's id claimed by a row (the fix the message prescribes) -> PASS again
--
-- BUILD IN THE EXECUTING LOCUS FIRST, then resolve (851-cduu): inside the WSL gate lane,
-- resolve-first once found the checkout's Windows .exe and handed it a path it could not see.
--
-- Usage: tillandsias-plan script run scripts/lua/test-tray-surface-parity-gate.lua
-- Verdict: ok:tray-surface-parity-gate:<n> | violation:tray-surface-parity-gate:<f>-failed
--          | could-not-run:tray-surface-parity-gate:<reason>

local fixture = require "common.fixture"
local T = fixture.new("tray-surface-parity-gate")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()

if fixture.which("cargo") then
    local b = T:run{ "cargo", "build", "-q", "--release", "-p", "tillandsias-policy", cwd = ROOT, timeout_ms = 1800000 }
    if b.code ~= 0 then
        out.line(b.stderr or "")
        T:cleanup()
        verdict.emit("could-not-run:tray-surface-parity-gate:policy-build-failed", 3)
    end
end
local probe = T:run{ SH, "-s", cwd = ROOT, timeout_ms = 60000, stdin =
    '. scripts/plan-binary-probe.sh\np="$(resolve_target_binary tillandsias-policy release "$PWD" 2>/dev/null)" || p=""\nprintf "%s" "$p"\n' }
local POLICY = text.trim(probe.stdout or "")
if POLICY == "" then
    T:cleanup()
    verdict.emit("could-not-run:tray-surface-parity-gate:no-policy-binary", 3)
end
if not fixture.is_abs(POLICY) then POLICY = ROOT .. "/" .. POLICY:gsub("^%./", "") end
POLICY = fixture.native_path(POLICY)

local pass, fail = 0, 0
local function ck(desc, want, hay, wrc, grc)
    if wrc ~= grc then
        out.line("  FAIL " .. desc .. " (expected rc=" .. wrc .. ", got rc=" .. tostring(grc) .. ")"); fail = fail + 1; return
    end
    if want ~= "" and not hay:find(want, 1, true) then
        out.line("  FAIL " .. desc .. " (output lacks: " .. want .. ")"); fail = fail + 1; return
    end
    out.line("  ok   " .. desc); pass = pass + 1
end

local D = T:scratch("root")
for _, p in ipairs{ "crates/tillandsias-host-shell/src", "crates/tillandsias-windows-tray/src", "crates/tillandsias-macos-tray/src" } do
    fs.mkdir(D.rel .. "/" .. p)
end

local function write_menu_source(extra)
    local t = { "pub mod ids {", '    pub const STATUS: &str = "status";', '    pub const SEPARATOR: &str = "---";',
        '    pub const LABEL_COPY: &str = "Not An Id — UI copy";' }
    if extra ~= "" then t[#t + 1] = extra end
    t[#t + 1] = "}"
    fs.write(D.rel .. "/crates/tillandsias-host-shell/src/menu_state.rs", table.concat(t, "\n") .. "\n")
end
local function write_windows_source(mode)
    local t = {}
    if mode == "annotated" then t[#t + 1] = "    // parity-surface: notification.fixture-toast" end
    t[#t + 1] = "    hwnd.balloon("
    t[#t + 1] = "    // parity-surface: tooltip.fixture-tooltip"
    t[#t + 1] = "fn compose_tooltip(version: &str) -> String {"
    fs.write(D.rel .. "/crates/tillandsias-windows-tray/src/notify_icon.rs", table.concat(t, "\n") .. "\n")
end
local function write_macos_source()
    fs.write(D.rel .. "/crates/tillandsias-macos-tray/src/action_host.rs",
        "// parity-surface: notification.fixture-crash\nfn notify_crash_loop(reason: &str) {\n")
end
local function write_matrix(row, baseline)
    local t = { "features:", '  - capability: "Fixture toast"', '    class: "notification"',
        '    surfaces: ["notification.fixture-toast", "notification.fixture-crash", "tooltip.fixture-tooltip"]',
        '    linux: "n/a"', '    macos: "unknown"', '    windows: "done"', '    parity: "platform-specific"' }
    if row ~= "" then t[#t + 1] = row end
    t[#t + 1] = "surface_baseline:"
    t[#t + 1] = '  - "menu.status"'
    if baseline ~= "" then t[#t + 1] = '  - "' .. baseline .. '"' end
    fs.write(D.rel .. "/matrix.yaml", table.concat(t, "\n") .. "\n")
end
local function run_gate()
    local r = T:run{ POLICY, "parity-surfaces", "--matrix", D.abs .. "/matrix.yaml", "--repo-root", D.abs, cwd = ROOT }
    return (r.stdout or "") .. (r.stderr or ""), r.code
end

-- case A: clean fixture passes; the label copy constant is NOT a surface
write_menu_source(""); write_windows_source("annotated"); write_macos_source(); write_matrix("", "")
local o, rc = run_gate()
ck("clean fixture passes", "Tray surfaces:", o, 0, rc)
ck("label-copy constant is not extracted as a surface", "", o, 0, rc)

-- case B: a NEW menu id with no claiming row fails, naming id + columns
write_menu_source('    pub const NEW_THING: &str = "new-thing";')
o, rc = run_gate()
ck("new unclaimed menu id fails", "MISSING ROW: surface 'menu.new-thing'", o, 1, rc)
ck("failure names the columns to fill", "linux/macos/windows columns", o, 1, rc)

-- case C: an unannotated declaration site fails, naming file:line
write_menu_source(""); write_windows_source("unannotated")
o, rc = run_gate()
ck("unannotated declaration site fails", "UNANNOTATED SURFACE: crates/tillandsias-windows-tray/src/notify_icon.rs:1", o, 1, rc)
write_windows_source("annotated")

-- case D: a baseline entry whose surface is gone fails as stale
write_matrix("", "menu.retired-thing")
o, rc = run_gate()
ck("stale baseline entry fails", "STALE BASELINE: 'menu.retired-thing'", o, 1, rc)

-- case E: claiming B's id by a row (the prescribed fix) passes again
write_menu_source('    pub const NEW_THING: &str = "new-thing";')
write_matrix('  - capability: "Fixture new thing"\n    class: "menu"\n    surfaces: ["menu.new-thing"]\n' ..
    '    linux: "todo"\n    macos: "todo"\n    windows: "done"\n    parity: "platform-specific"', "")
o, rc = run_gate()
ck("claiming row makes the same surface pass", "Tray surfaces:", o, 0, rc)

out.line("tray-surface-parity-gate: " .. pass .. " passed, " .. fail .. " failed")
T:cleanup()
if fail == 0 then verdict.emit("ok:tray-surface-parity-gate:" .. pass, 0) end
verdict.emit("violation:tray-surface-parity-gate:" .. fail .. "-failed", 1)
