#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release
--
-- trace-coverage.lua — compute the evidence bundle's trace_coverage_summary from the annotations
-- in source, list ghost traces, and run the ghost-trace ratchet. Replaces scripts/trace-coverage.sh
-- (order 2624-tclu); the scan and the ratchet live in lib/lua/common/trace_coverage.lua, which
-- scripts/lua/check-ghost-traces.lua shares, and the rationale is in that module's header.
--
-- Usage: tillandsias-plan script run scripts/lua/trace-coverage.lua [-- --json|--ghosts|--gate] [--root DIR]
--   --root defaults to the repository root (git rev-parse --show-toplevel).
--
-- Output is the .sh's, byte for byte, then one verdict line, except in --gate mode, whose
-- success line already was the verdict:
--   (default)  trace_coverage: specs=N traced=N ghost=N annotations=N files=N
--              ok:trace-coverage:ghost=N                                     exit 0
--   --json     {...}                then ok:trace-coverage:json:ghost=N       exit 0
--   --ghosts   ok: no ghost traces  then ok:trace-coverage:no-ghosts          exit 0
--              the listing          then violation:trace-coverage:ghosts=N    exit 1
--   --gate     ok:ghost-trace-gate baseline=N current=N                       exit 0
--              the drift report     then violation:ghost-trace-gate:introduced=N,stale=N  exit 1
--   bad option: usage on stderr     then refused:trace-coverage:usage         exit 2
--   a tool that did not finish:          could-not-run:trace-coverage:<why>  exit 3

local TC = require "common.trace_coverage"

local MODE, ROOT = nil, nil
do
    local i = 1
    while arg[i] do
        local a = arg[i]
        if a == "--root" then
            ROOT = arg[i + 1]
            i = i + 2
        elseif MODE == nil and (a == "--json" or a == "--ghosts" or a == "--gate") then
            MODE = a:sub(3)
            i = i + 1
        else
            io.stderr:write("usage: trace-coverage.lua [--json|--ghosts|--gate] [--root DIR]\n")
            verdict.emit("refused:trace-coverage:usage", 2)
        end
    end
end
MODE = MODE or "summary"
if ROOT == nil or ROOT == "" then
    ROOT = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }).stdout or "")
end
if ROOT == "" then verdict.emit("could-not-run:trace-coverage:no-root", 3) end

local s, why = TC.scan(ROOT)
if not s then verdict.emit("could-not-run:trace-coverage:" .. why, 3) end
local ghost = #s.ghosts

if MODE == "summary" then
    print(string.format("trace_coverage: specs=%d traced=%d ghost=%d annotations=%d files=%d",
        s.specs, s.traced, ghost, s.annotations, s.files))
    verdict.emit("ok:trace-coverage:ghost=" .. ghost, 0)
elseif MODE == "json" then
    local q = {}
    for i, g in ipairs(s.ghosts) do q[i] = '"' .. g .. '"' end
    print(string.format('{"specs":%d,"traced":%d,"ghost":%d,"annotations":%d,"files":%d,"ghost_specs":[%s]}',
        s.specs, s.traced, ghost, s.annotations, s.files, table.concat(q, ",")))
    verdict.emit("ok:trace-coverage:json:ghost=" .. ghost, 0)
elseif MODE == "ghosts" then
    if ghost == 0 then
        print("ok: no ghost traces")
        verdict.emit("ok:trace-coverage:no-ghosts", 0)
    end
    print("ghost-traces: " .. ghost .. " spec(s) referenced by @trace do not exist")
    for _, g in ipairs(s.ghosts) do
        print("  spec:" .. g)
        for _, en in ipairs(s.entries) do
            if en[1] == g then print("    " .. en[2] .. ":" .. en[3]) end
        end
    end
    print("REMEDY: create the spec, archive the change that defines it, or delete the annotation.")
    verdict.emit("violation:trace-coverage:ghosts=" .. ghost, 1)
end

local g
g, why = TC.gate(ROOT, s.ghosts)
if not g then verdict.emit("could-not-run:trace-coverage:" .. why, 3) end
if g.ok then verdict.emit(g.lines[#g.lines], 0) end
for _, l in ipairs(g.lines) do print(l) end
verdict.emit("violation:ghost-trace-gate:introduced=" .. g.introduced .. ",stale=" .. g.stale, 1)
