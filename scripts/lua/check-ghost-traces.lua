#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1842-2q4g, spec:ci-release
-- @env TILLANDSIAS_GHOST_TRACE_ROOT
-- @read-env TILLANDSIAS_GHOST_TRACE_ROOT
--
-- check-ghost-traces.lua — the ghost-trace ratchet at the preflight door.
--
-- WHY. The ghost-trace gate (trace-coverage --gate) used to run only at the END of the full
-- gate, so a one-line trace naming an absent spec cost an hour-long eviction
-- (#607, 2026-10-23, spec:forge-container). The same check takes well under a
-- second (measured 0.4 s), far inside the door's per-guard deadline, so it is
-- asked here, over the whole tree, with the gate's own semantics: a ghost not
-- in openspec/ghost-trace-baseline.txt is refused and NAMED, and a baseline
-- entry that is no longer a ghost is refused too (the baseline only shrinks).
--
-- The tree is TILLANDSIAS_GHOST_TRACE_ROOT when set (the fixture's scratch
-- trees), else the repository root.
--
-- VERDICTS: ok:ghost-traces:<gate line> | violation:ghost-traces:<n> line(s)

local root = env.get("TILLANDSIAS_GHOST_TRACE_ROOT")
if root == nil or root == "" then
    local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
    root = text.trim(top.stdout or "")
end
if root == "" then
    verdict.could_not_run("ghost-traces", "no tree root: git rev-parse --show-toplevel did not answer")
end
-- The ratchet is lib/lua/common/trace_coverage.lua, the same module scripts/lua/trace-coverage.lua
-- runs (2624-tclu: it replaced scripts/trace-coverage.sh), asked in-process.
local TC = require "common.trace_coverage"
local s, why = TC.scan(root)
if not s then verdict.could_not_run("ghost-traces", "the trace scan did not finish: " .. why) end
local g
g, why = TC.gate(root, s.ghosts)
if not g then verdict.could_not_run("ghost-traces", "the ratchet did not finish: " .. why) end
if g.ok then
    verdict.emit("ok:ghost-traces:" .. g.lines[#g.lines], 0)
end
local body = table.concat(g.lines, "\n")
local n = 0
for _, l in ipairs(text.lines(body)) do
    if l ~= "" then
        log.raw("  " .. l)
        if l:match("^%s+spec:") then n = n + 1 end
    end
end
log.raw("  why: a @trace names a spec that does not exist; the full gate refuses this tree an hour from now")
log.raw("  remedy: create the spec, archive the change defining it, or delete the annotation")
verdict.emit("violation:ghost-traces:" .. n .. " spec(s)", 1)
