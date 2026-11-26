-- @env PATH HOME
-- @trace order:2083-rmcn, order:2410-g5vq, spec:default-image
--
-- test-claude-forge-remote-control-args.lua — the Claude forge entrypoint joins Remote Control
-- named after TILLANDSIAS_CLAUDE_SESSION_NAME, only when the installed claude advertises
-- --remote-control. Ported from the .sh of the same name (2410-g5vq).
--
-- The function is cut from the entrypoint and run in bash against a stub CC_BIN:
--   1 the function exists in the entrypoint
--   2 supported   name set, --help mentions --remote-control -> args appended
--   3 unsupported name set, --help lacks it                  -> nothing appended
--   4 unset       no name                                    -> nothing appended
--   5 wiring      the entrypoint calls it
--
-- Usage: tillandsias-plan script run scripts/lua/test-claude-forge-remote-control-args.lua
-- Verdict: ok:claude-forge-remote-control-args:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("claude-forge-remote-control-args")
local SH = fixture.posix_shell()
local EP = fs.read("images/default/entrypoint-forge-claude.sh"):gsub("\r", "")
local fn = ("\n" .. EP):match("\n(append_claude_remote_control_args%(%)%s*{\n.-\n})\n")
T:arm("1 append_claude_remote_control_args is in the entrypoint", fn ~= nil)
if not fn then T:finish() end
local d = T:scratch()
fs.write(d.rel .. "/fn.sh", fn .. "\n")
fs.write(d.rel .. "/claude-rc", '#!/bin/sh\necho "  --remote-control [name]  Start remote control"\n')
fs.write(d.rel .. "/claude-old", '#!/bin/sh\necho "  -p, --print"\n')
local function case(bin, name, start)
    local body = 'set -u\n. "$1/fn.sh"\nCC_BIN="$1/' .. bin .. '"\n'
        .. (name and ('TILLANDSIAS_CLAUDE_SESSION_NAME="' .. name .. '"\n') or "unset TILLANDSIAS_CLAUDE_SESSION_NAME\n")
        .. "claude_forge_args=(" .. start .. ")\nappend_claude_remote_control_args\n"
        .. 'printf "%s|%s\\n" "${#claude_forge_args[@]}" "${claude_forge_args[*]}"\n'
    local r = T:run{ SH, "-s", "--", d.abs, stdin = body, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 30000 }
    return text.trim(r.stdout or "") .. ((r.code ~= 0) and (" rc=" .. tostring(r.code) .. " " .. (r.stderr or "")) or "")
end
T:run{ "chmod", "+x", d.abs .. "/claude-rc", d.abs .. "/claude-old" }
local got = case("claude-rc", "tillandsias-forge", "--dangerously-skip-permissions")
T:arm("2 supported: the remote-control args are appended",
    got == "5|--dangerously-skip-permissions --remote-control tillandsias-forge --name tillandsias-forge", got)
got = case("claude-old", "tillandsias-forge", "")
T:arm("3 unsupported: nothing is appended", got == "0|", got)
got = case("claude-rc", nil, "")
T:arm("4 unset: nothing is appended", got == "0|", got)
local wired = false
for l in (EP .. "\n"):gmatch("([^\n]*)\n") do if l == "append_claude_remote_control_args" then wired = true end end
T:arm("5 the entrypoint calls append_claude_remote_control_args", wired)
T:finish()
