-- @trace order:2768-ys8s
--
-- common/proc.lua — a process outcome, TYPED ONCE.
--
--   local cp = require "common.proc"
--   local r = cp.run{ argv = { "git", "rev-parse", "HEAD" }, timeout_ms = 120000 }
--   r.outcome   -- "ran" | "failed" | "could-not-run"
--   r.why       -- one line, for "failed" and "could-not-run"
--   (every field proc.run returned is still on r: code, stdout, stderr, status, ...)
--
-- THE THREE WORDS:
--   ran            the program exited 0 and its capture is whole
--   failed         the program RAN and exited non-zero, capture whole: an answer,
--                  the caller reads r.code and decides what it means
--   could-not-run  no answer exists: spawn failed, policy refused it, it timed
--                  out, a signal killed it, or its capture was clipped
--
-- WHY THIS EXISTS (coordinator steering 2026-12-10; triage report R1): the
-- shell pitfall of a failed command reading as an answer moved into the Lua
-- ports. proc.run never raises for a missing program; it returns
-- status=spawn_failed with no code. A decider that reads `r.code == 0` turns
-- that into a plain "no", indistinguishable from the program saying no. The
-- pilot, check-added-test-is-referenced.lua, printed ok when git could not
-- spawn: "rev-parse failed" read as "the base ref is unavailable, skip".
--
-- The rule for callers: branch on "failed" for the program's answer, and
-- refuse on "could-not-run". Never fold could-not-run into failed.
--
-- Uses only proc.run and require (present since 2080-zcur), so a decider that
-- adopts it keeps the stable runner surface.

local M = {}

-- outcome(r) classifies a table proc.run already returned.
function M.outcome(r)
    local st = r.status
    if st == "exited" then
        if r.truncated then
            return "could-not-run", "output was clipped (truncated capture), so it cannot be judged"
        end
        if r.code == 0 then return "ran", nil end
        return "failed", "exited " .. tostring(r.code)
    end
    if st == "spawn_failed" then
        return "could-not-run", "could not start: " .. ((r.stderr or ""):gsub("\n.*", ""))
    end
    if st == "timed_out" then return "could-not-run", "timed out" end
    if st == "signaled" then return "could-not-run", "killed by signal " .. tostring(r.signal) end
    if st == "policy_denied" or st == "policy_consent_required" then
        return "could-not-run", "refused by command policy (" .. tostring(r.rule_id) .. ")"
    end
    return "could-not-run", "unknown proc.run status " .. tostring(st)
end

-- run(spec) is proc.run(spec) plus r.outcome and r.why.
-- 2800-b8st: bare proc.run RAISES on a truncated capture; here truncation is
-- TYPED instead (outcome "could-not-run"), so this door opts in to receive the
-- clipped table. A caller passing allow_truncated itself keeps its own choice.
--
-- The checkout's library can run under an OLDER installed binary (a pre-push hook
-- resolves the one on PATH), whose proc.run refuses the field it does not know,
-- before it spawns anything. That binary never raises on truncation, so the same
-- call without the field gives the same typed answer. Only the field added HERE is
-- retried away; any other error, and a caller's own allow_truncated, still raises.
function M.run(spec)
    local r
    if spec.allow_truncated ~= nil then
        r = proc.run(spec)
    else
        local opted = { allow_truncated = true }
        for k, v in pairs(spec) do opted[k] = v end
        local ok, res = pcall(proc.run, opted)
        if ok then
            r = res
        elseif tostring(res):find("unknown field 'allow_truncated'", 1, true) then
            r = proc.run(spec)
        else
            error(res, 0)
        end
    end
    r.outcome, r.why = M.outcome(r)
    return r
end

return M
