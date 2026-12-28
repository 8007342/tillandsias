-- @trace order:2910-k2ny
--
-- common.line_scan: ask the whole file once before asking every line.
--
-- A checker that runs a matcher on each line of a few thousand files pays one
-- Lua-to-Rust call (or one pattern search) per line, and almost every file holds
-- no match at all. These two questions are asked once per file, and only a file
-- that answers true needs the line loop. Measured on yoga 2026-12-16:
-- check-podman-sync-budgets 2020 -> 520 ms.
--
-- THE CONTRACT IS ONE-SIDED. `false` means no line can match, so skipping the
-- file cannot change a verdict. `true` means only "look at the lines": the line
-- loop keeps every filter, count and message it had. Never report from `true`.
--
--   local scan = require "common.line_scan"
--   if scan.may_match(body, RE) then for _, l in ipairs(text.lines(body)) do ... end end
--   if scan.may_contain(body, { "certutil", "trust anchor" }) then ... end

local M = {}

-- may_match(body, re): can text.is_match(line, re) hold for some text.lines line?
-- `(?m)` gives ^ and $ their per-line meaning. Two shapes would make `false`
-- wrong, so both answer true and the caller scans:
--   * a "\r" in the body: text.lines drops it, so `x$` matches the line and
--     not the body;
--   * \A, \z or an inline flag in the pattern: they read the ends of the whole
--     string, or undo the (?m).
function M.may_match(body, re)
    if body:find("\r", 1, true) then return true end
    if re:find("\\[Az]") or re:find("%(%?[%a%-]") then return true end
    return text.is_match(body, "(?m)" .. re)
end

-- may_contain(body, literals): does the body hold any of these plain strings?
-- The caller names literals that every matching line must contain one of.
function M.may_contain(body, literals)
    for _, s in ipairs(literals) do
        if body:find(s, 1, true) then return true end
    end
    return false
end

return M
