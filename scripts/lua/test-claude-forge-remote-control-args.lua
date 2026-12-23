#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace spec:default-image, order:2083-rmcn
--
-- test-claude-forge-remote-control-args.lua — the Claude forge entrypoint joins
-- Remote Control named after TILLANDSIAS_CLAUDE_SESSION_NAME, only when the
-- installed claude advertises --remote-control. Lua port of the .sh fixture.
--
-- Runs the REAL append_claude_remote_control_args cut from
-- images/default/entrypoint-forge-claude.sh, against stub CC_BIN binaries:
--   1 SUPPORTED   name set, --help mentions --remote-control -> args appended
--   2 UNSUPPORTED name set, --help lacks it                  -> nothing appended
--   3 UNSET       no name                                    -> nothing appended
--   4 WIRED       the entrypoint actually calls the function
-- Pre-fix: the function does not exist -> every behaviour arm fails.
--
-- Usage: tillandsias-plan script run scripts/lua/test-claude-forge-remote-control-args.lua
-- Verdict: ok:claude-forge-remote-control-args:<n> arms | violation:claude-forge-remote-control-args:<n>-failed

local NAME = "claude-forge-remote-control-args"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local EP_REL = "images/default/entrypoint-forge-claude.sh"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local ok_read, ep = pcall(fs.read, EP_REL)
if not ok_read or not ep then verdict.could_not_run(NAME, "cannot read " .. EP_REL) end

-- Cut the function exactly as the .sh did: from its header line to the first "}" line.
local fn_lines, inside = {}, false
for _, l in ipairs(text.lines(ep)) do
    if not inside and l:match("^append_claude_remote_control_args%(%)") then inside = true end
    if inside then
        fn_lines[#fn_lines + 1] = l
        if l:match("^}") then break end
    end
end
local FN = table.concat(fn_lines, "\n")

local REL = "target/plan-scratch/claude-rc-args-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/claude-rc", '#!/bin/sh\necho "  --remote-control [name]  Start remote control"\n')
fs.write(REL .. "/claude-old", '#!/bin/sh\necho "  -p, --print"\n')
proc.run({ argv = { "chmod", "+x", ABS .. "/claude-rc", ABS .. "/claude-old" } })

-- $1 = CC_BIN, $2 = session name ("-" = unset), $3 = initial args ("-" = none).
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    FN,
    'declare -F append_claude_remote_control_args >/dev/null || { echo "MISSING"; exit 4; }',
    'CC_BIN="$1"',
    'if [ "$2" = "-" ]; then unset TILLANDSIAS_CLAUDE_SESSION_NAME; else TILLANDSIAS_CLAUDE_SESSION_NAME="$2"; fi',
    'claude_forge_args=()',
    '[ "$3" = "-" ] || claude_forge_args=("$3")',
    'append_claude_remote_control_args',
    'echo "N=${#claude_forge_args[@]}"',
    'echo "ARGS=${claude_forge_args[*]}"',
}, "\n") .. "\n")

local SH = fixture.posix_shell()
local function run(bin, name, initial)
    local r = proc.run({ argv = { "env", "-u", "TILLANDSIAS_CLAUDE_SESSION_NAME", SH, ABS .. "/drive.sh",
        ABS .. "/" .. bin, name, initial }, timeout_ms = 30000 })
    local o = r.stdout or ""
    return { n = o:match("N=(%d+)"), args = o:match("ARGS=([^\n]*)"), raw = o .. (r.stderr or "") }
end

local s = run("claude-rc", "tillandsias-forge", "--dangerously-skip-permissions")
arm("1 SUPPORTED appends --remote-control and --name",
    s.args == "--dangerously-skip-permissions --remote-control tillandsias-forge --name tillandsias-forge", s.raw)
local u = run("claude-old", "tillandsias-forge", "-")
arm("2 UNSUPPORTED appends nothing", u.n == "0", u.raw)
local n = run("claude-rc", "-", "-")
arm("3 UNSET appends nothing", n.n == "0", n.raw)
local wired = false
for _, l in ipairs(text.lines(ep)) do
    if l == "append_claude_remote_control_args" then wired = true end
end
arm("4 WIRED the entrypoint calls append_claude_remote_control_args", wired, "no bare call line")

proc.run({ argv = { "rm", "-rf", ABS } })

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
