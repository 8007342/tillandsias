-- test-lean-setup-entries.lua — the lean image's two entries (order 3043-bfsk).
--
-- Usage, inside the built lean image (its lua, lfs and entries):
--   lua test-lean-setup-entries.lua [<bin dir, default /usr/local/bin>]
-- Prints ok:lean-setup-entries:<n>/<n>, or a FAIL line per arm and exits 1.
--
-- tillandsias-lean runs one-shots: only lean, lake, elan and lean-lsp-mcp.
-- tillandsias-lean-service runs a project's declared [[services]] command,
-- which the host validated, so it admits a project binary by absolute path.
-- An inherited TILLANDSIAS_LEAN_ENTRY=service must not open the one-shot gate.
-- NEGATIVE CONTROL (verified 2026-12-22): on the image before 3043-bfsk the
-- service entry does not exist and the one-shot entry refuses the project
-- binary, so arm 2 fails with refused:lean:program.
--
-- @trace spec:lean-forge-toolchain, order:3043-bfsk

local bin = arg[1] or "/usr/local/bin"
local scratch = os.getenv("TMPDIR") or "/tmp"
local prog = scratch .. "/lemma-finder-stub"
local f = assert(io.open(prog, "w"))
f:write("#!/bin/sh\necho stub-ran \"$@\"\n"); f:close()
os.execute("chmod 0755 '" .. prog .. "'")

local function run(cmd)
    local p = assert(io.popen("cd / && " .. cmd .. " 2>&1; echo rc=$?"))
    local out = p:read("a"); p:close()
    return tonumber(out:match("rc=(%d+)%s*$")), out
end

local arms, fails = 0, 0
local function arm(name, cmd, want_rc, want_text)
    arms = arms + 1
    local rc, out = run(cmd)
    if rc ~= want_rc or not out:find(want_text, 1, true) then
        fails = fails + 1
        print("FAIL:" .. name .. ": rc=" .. tostring(rc) .. " want " .. want_rc
            .. " and '" .. want_text .. "'; got: " .. out:gsub("\n", " | "))
    end
end

arm("one-shot refuses a project binary",
    bin .. "/tillandsias-lean " .. prog .. " serve", 69, "refused:lean:program:" .. prog)
arm("service admits the declared binary and execs it",
    bin .. "/tillandsias-lean-service " .. prog .. " serve --port 7701", 0, "stub-ran serve --port 7701")
arm("service refuses a relative program",
    bin .. "/tillandsias-lean-service lemma-finder serve", 69, "refused:lean:service-program:lemma-finder")
arm("an inherited service mode does not open the one-shot gate",
    "TILLANDSIAS_LEAN_ENTRY=service " .. bin .. "/tillandsias-lean " .. prog, 69, "refused:lean:program:")
arm("one-shot still runs lean",
    bin .. "/tillandsias-lean lean --version", 0, "Lean")

os.remove(prog)
if fails > 0 then os.exit(1) end
print(string.format("ok:lean-setup-entries:%d/%d", arms, arms))
