-- @trace order:1134-u934, order:1140-i6ct, order:2859-vktr, spec:tillandsias-vault
--
-- common/vault_shutdown.lua — the verdict of the live vault-shutdown fixture
-- (scripts/lua/test-vault-shutdown-forwards-sigterm.lua), as a module so the
-- hermetic test-vault-shutdown-fixture-classifier.lua drives it with injected
-- values and never a container. Moved out of the retired .sh, where it was a
-- bash function that fixture sourced (2859-vktr); the words and codes are the same.
--
--   local vs = require "common.vault_shutdown"
--   local rc, lines = vs.classify(elapsed_s, budget_s, exit_code, entrypoint)
--     entrypoint: "match" | "differs" | "unknown" (the image's entrypoint hash
--     against this tree's images/vault/entrypoint.sh)
--     rc: 0 green, 1 FAIL (this tree's entrypoint and a bad stop),
--         4 stale image, 3 cannot attribute
--     lines: the report, one string per line
--
-- THE MEASUREMENT IS CLASSIFIED BEFORE THE VINTAGE IS CONSULTED. A red on this
-- tree's entrypoint is a FAIL whatever else is true; the entrypoint verdict
-- only decides who a red is ABOUT. A classifier that looked at vintage first
-- could never fail (yoga, 1140-i6ct); the classifier fixture's arm 3 holds that.

local M = {}

function M.classify(elapsed, budget, exit_code, entrypoint)
    local e, b = tonumber(elapsed), tonumber(budget)
    local stalled = e ~= nil and b ~= nil and e >= b
    local bad_exit = tostring(exit_code) ~= "0"
    local L = {}
    if not stalled and not bad_exit then
        if entrypoint == "differs" then
            L[1] = "ok: stopped in " .. elapsed .. "s (< " .. budget .. "s) with exit 0 — NOTE: the container is not running this tree's entrypoint, so this passes the IMAGE, not the checkout"
        else
            L[1] = "ok: stopped in " .. elapsed .. "s (< " .. budget .. "s) with exit 0 — SIGTERM is forwarded"
        end
        return 0, L
    end
    if stalled then
        L[#L + 1] = "measured: stop took " .. elapsed .. "s, at or over the " .. budget .. "s budget — SIGTERM did not reach the server"
    end
    if bad_exit then
        if tostring(exit_code) == "137" then
            L[#L + 1] = "measured: ExitCode 137 — the container was SIGKILLed at the end of its grace"
        else
            L[#L + 1] = "measured: ExitCode " .. tostring(exit_code) .. ", want 0"
        end
    end
    if entrypoint == "differs" then
        L[#L + 1] = "could-not-run:stale-image (1140-i6ct) — the container runs a DIFFERENT entrypoint than images/vault/entrypoint.sh in this checkout, so this red is about the IMAGE, not the source. Rebuild the vault image and re-run; do not file it as 1134-u934."
        return 4, L
    elseif entrypoint == "unknown" then
        L[#L + 1] = "could-not-run:cannot-attribute (1140-i6ct) — the measurement is red but the container's entrypoint could not be read, so it cannot be attributed to this tree or to a stale image. 965-sxec: a check that could not evaluate the thing it names does not get to report a verdict about it."
        return 3, L
    end
    L[#L + 1] = "FAIL: the container runs THIS TREE's entrypoint and still did not stop cleanly — the 1134-u934 defect (1134-u934)"
    return 1, L
end

return M
