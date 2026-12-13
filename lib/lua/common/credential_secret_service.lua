-- @trace order:1265-8qr6, order:988-7kxf, order:2837-5rte
--
-- credential_secret_service.lua — slice 2 of porting scripts/check-credential-channel.sh
-- to Lua (coordinator ruling 2026-12-12, option b: port every branch as a byte-parity
-- slice, then repoint images/default/lib-common.sh ONCE at the end). This is the .sh's
-- _ccc_secret_service_state: does the user bus serve org.freedesktop.secrets?
-- The .sh stays the guard; nothing calls this yet.
--
-- ANSWERS (the return value, printed by the caller; the .sh prints it without a newline):
--   not-applicable   busctl is not on PATH (macOS, a forge, a headless server)
--   unknown          the probe never answered: killed by the 5 s bound (rc 124), or
--                    died on a signal (rc >= 128; 1265-8qr6 is gnome-keyring-daemon
--                    aborting, SIGABRT, rc 134)
--   serving          the listing names org.freedesktop.secrets
--   not-serving      busctl answered and the listing does not name it, including a
--                    busctl that exits non-zero below 124: it RAN and said "no"
-- `not-applicable` and `unknown` both permit the gh probe downstream: "I could not ask"
-- must never become "you have no credential" (1189-2ra5).
-- No stderr: the .sh discards busctl's and its timeout helper's.
--
-- NAMED DIFFERENCE D1: with neither timeout(1) nor gtimeout(1) (a stock Mac), the .sh's
-- _ccc_timeout refuses to run busctl and returns 127, which this function reads as
-- not-serving although nothing was asked. The runner bounds the child itself, so here
-- busctl is asked. Not a parity world: it needs a host with busctl and no timeout(1).
--
-- NAMED DIFFERENCE D2: the .sh function prints the bare word. The driver verb
-- (check-credential-channel.lua -- secret-service) prints ok:credential-secret-service:<word>,
-- because the runner refuses a script that ends without a verdict line. M.state() returns
-- the bare word, and the guard, once ported, calls M.state(), not the driver.

local M = {}

M.BOUND_MS = 5000

-- `r` is a proc.run result; split out so a fixture can feed it worlds directly.
function M.classify(r)
    if r.status == "spawn_failed" then return "not-applicable" end
    if r.status == "timed_out" or r.status == "signaled" then return "unknown" end
    local code = tonumber(r.code) or 0
    if code == 124 or code >= 128 then return "unknown" end
    if text.contains(r.stdout or "", "org.freedesktop.secrets") then return "serving" end
    return "not-serving"
end

function M.state()
    -- raw proc.run reports a program that is not on PATH as status=spawn_failed
    -- (`command -v busctl` in the .sh)
    return M.classify(proc.run{ argv = { "busctl", "--user", "list", "--no-pager" }, timeout_ms = M.BOUND_MS })
end

return M
