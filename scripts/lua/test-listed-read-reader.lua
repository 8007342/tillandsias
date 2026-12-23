#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2417-jzhh, order:2910-k2ny
--
-- test-listed-read-reader.lua: common.listed_read.reader, which the census
-- arms of ten fixtures use (2417-jzhh, the B-fixture batch). A loop that
-- filters as it walks reads each file through R:read(f); R:done() then blocks
-- (exit 2) naming every file that failed, once, as read_all does.
--
-- A driver script in scratch reads a readable file and a chmod 000 one (the
-- locked one twice). chmod 000 does not stop root, so a planted file that
-- still reads skips rather than passing.
--
-- It also covers common.line_scan (2910-k2ny), the whole-file question those
-- loops ask before they walk a file's lines: `false` must mean that no line
-- matches, whatever the line endings or the pattern.
--
-- Usage: tillandsias-plan script run scripts/lua/test-listed-read-reader.lua

local fixture = require "common.fixture"
local T = fixture.new("listed-read-reader")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local W = T:scratch("reader")

-- ── common.line_scan ──
local scan = require "common.line_scan"
local function any_line(body, re)
    for _, l in ipairs(text.lines(body)) do if text.is_match(l, re) then return true end end
    return false
end
local BODIES = { "", "\n", "alpha", "alpha\nbeta\n", "alpha\r\nbeta\r\n", "  beta x\n", "a\n\nbeta", "alpha\rbeta\n", "be\nta\n", "\n\nbeta\n\n" }
local RES = { "beta", "^beta", "beta$", "^$", "^[[:space:]]*beta( |$)", "(^|[^a-z])beta", [[\Abeta]], [[beta\z]], [[\bbeta\b]], "(?i)BETA", "(?-m)^beta", "a$" }
local wrong, skipped, kept = {}, 0, 0
for i, b in ipairs(BODIES) do
    for j, re in ipairs(RES) do
        local may, line = scan.may_match(b, re), any_line(b, re)
        if line and not may then wrong[#wrong + 1] = "body " .. i .. " pattern " .. j end
        if not may then skipped = skipped + 1 elseif line then kept = kept + 1 end
    end
end
T:arm("line_scan: may_match never answers false for a body with a matching line", #wrong == 0 and kept > 20, kept .. " kept; wrong: " .. table.concat(wrong, ", "))
T:arm("line_scan CONTROL: it does answer false, so files are skipped", skipped > 20 and scan.may_match("alpha\n", "beta") == false, "skipped=" .. skipped)
T:arm("line_scan: CRLF, where the whole body alone would miss the line", any_line("beta\r\n", "beta$")
    and not text.is_match("beta\r\n", "(?m)beta$") and scan.may_match("beta\r\n", "beta$"), "a line hidden by its \\r")
T:arm("line_scan: may_contain finds any literal, as plain text", scan.may_contain("x a.b y", { "zz", "a.b" })
    and not scan.may_contain("x aXb y", { "zz", "a.b" }) and not scan.may_contain("x", {}), "plain find")

-- The checks that ask line_scan and have no red fixture of their own: each must
-- still refuse one planted site. (TOK is split so no scan finds it in this file.)
local TOK = "--ex" .. "pect none"
for _, d in ipairs{ "scripts", "crates", "crates/a", "crates/a/src", "crates/a/tests", "crates/tillandsias-core", "crates/tillandsias-core/src" } do fs.mkdir(W.rel .. "/" .. d) end
fs.write(W.rel .. "/scripts/caller.sh", "run-health " .. TOK .. "\n")
fs.write(W.rel .. "/crates/tillandsias-core/src/wsl.rs", "// owner\n")
fs.write(W.rel .. "/crates/a/src/lib.rs", 'fn launch_undocumented() {\n    net(ENCLAVE_NET);\n    Command::new("wsl.exe");\n}\n')
fs.write(W.rel .. "/crates/a/tests/t.rs", "fn t() {\n    let s = MetricsSampler::" .. "new();\n}\n")
fs.write(W.rel .. "/spec.md", "- `fn launch_documented`\n")
local function red(name, want, e, args)
    local argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/" .. name .. ".lua" }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    argv.cwd, argv.env, argv.env_unset, argv.timeout_ms = ROOT, e, { "TILLANDSIAS_*" }, 60000
    local r = T:run(argv)
    T:arm("line_scan: " .. name .. " still refuses a planted site", r.code == 1 and text.contains(r.stdout or "", want),
        "rc=" .. tostring(r.code) .. " " .. ((r.stdout or "") .. (r.stderr or "")):sub(-300):gsub("\n", " | "))
end
red("check-enclave-expect-none-is-fixture-only", "violation:expect-none-fixture-only:1", { TILLANDSIAS_EXPECT_NONE_SCAN_ROOT = W.rel })
red("check-enclave-membership-documented", "violation:enclave-membership:undocumented=1", { TILLANDSIAS_ENCLAVE_SRC_ROOT = W.rel .. "/crates", TILLANDSIAS_ENCLAVE_SPEC = W.rel .. "/spec.md" })
red("check-wsl-exe-single-constructor", "violation:wsl-extra-constructor:1 site", { TILLANDSIAS_REPO_ROOT = W.abs })
red("check-test-host-paths", "violation:test-host-paths:1", {}, { "--", W.rel .. "/crates/a/tests/t.rs" })

fs.write(W.rel .. "/a.txt", "a\n")
fs.write(W.rel .. "/locked.txt", "b\n")
fs.write(W.rel .. "/driver.lua", table.concat({
    'local R = require("common.listed_read").reader("reader-probe")',
    'local got = 0',
    'for _, f in ipairs({ "' .. W.rel .. '/a.txt", "' .. W.rel .. '/locked.txt", "' .. W.rel .. '/locked.txt" }) do',
    '    if R:read(f) then got = got + 1 end',
    'end',
    'R:done()',
    'verdict.emit("ok:reader-probe:read=" .. got, 0)', "" }, "\n"))

local function run()
    local r = T:run{ PLAN, "script", "run", W.abs .. "/driver.lua", cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o, "rc=" .. tostring(r.code) .. " " .. o:sub(-400):gsub("\n", " | ")
end

T:must{ "chmod", "000", W.abs .. "/locked.txt" }
if pcall(fs.read, W.rel .. "/locked.txt") then
    T:run{ "chmod", "644", W.abs .. "/locked.txt" }
    T:skip("could-not-plant: chmod 000 left the file readable (running as root?)")
end
local rc, o, why = run()
T:arm("1 an unreadable file blocks at done(), exit 2", rc == 2 and text.contains(o, "blocked:reader-probe:unreadable:1"), why)
local _, named = o:gsub("unreadable: [^\n]*locked%.txt", "")
T:arm("2 the file is named once though it was read twice", named == 1, why)
T:arm("3 nothing after done() ran", not text.contains(o, "ok:reader-probe"), why)
T:run{ "chmod", "644", W.abs .. "/locked.txt" }
local rc2, o2, why2 = run()
T:arm("4 CONTROL readable again: every read answers and done() passes", rc2 == 0 and text.contains(o2, "ok:reader-probe:read=3"), why2)
T:finish()
