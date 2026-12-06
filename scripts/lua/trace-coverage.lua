-- @trace spec:ci-release
--
-- trace-coverage.lua — Lua port of scripts/trace-coverage.sh: compute the evidence bundle's
-- trace_coverage_summary from the annotations in source, and run the ghost-trace ratchet.
-- The rationale (why YAML and Markdown are scanned only for ANCHORED annotations, why plan/
-- and openspec/changes/ are excluded, why the baseline may only shrink) is in the .sh's header
-- and is not repeated here. Never write the literal annotation marker in this file's prose:
-- the scan reads .sh but not .lua today, and a port should not depend on that.
--
-- Usage: tillandsias-plan script run scripts/lua/trace-coverage.lua [-- --json|--ghosts|--gate] [--root DIR]
--
-- Output is the .sh's, byte for byte, followed by one verdict line, except in --gate mode,
-- whose own last line already was the verdict:
--   (default)  trace_coverage: specs=N traced=N ghost=N annotations=N files=N
--              ok:trace-coverage:ghost=N                                     exit 0
--   --json     {...}                then ok:trace-coverage:json:ghost=N       exit 0
--   --ghosts   ok: no ghost traces  then ok:trace-coverage:no-ghosts          exit 0
--              the listing          then violation:trace-coverage:ghosts=N    exit 1
--   --gate     ok:ghost-trace-gate baseline=N current=N                       exit 0
--              the drift report     then violation:ghost-trace-gate:introduced=N,stale=N  exit 1
--   bad option: usage on stderr     then refused:trace-coverage:usage         exit 2
--
-- Tool choice matches the .sh: `grep`, `find` and `sort` from PATH (sort for every ordering the
-- .sh printed, so the order is the host's sort's, as before). The awk/comm/cut stages are Lua.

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
            io.stderr:write("usage: trace-coverage.sh [--json|--ghosts|--gate]\n")
            verdict.emit("refused:trace-coverage:usage", 2)
        end
    end
end
MODE = MODE or "summary"
if ROOT == nil or ROOT == "" then
    ROOT = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }).stdout or "")
end
if ROOT == "" then verdict.emit("could-not-run:trace-coverage:no-root", 3) end
local BASELINE_FILE = "openspec/ghost-trace-baseline.txt"

local function run(argv, stdin)
    local r = proc.run({ argv = argv, cwd = ROOT, stdin = stdin, timeout_ms = 600000 })
    if r.status == "timed_out" then verdict.emit("could-not-run:trace-coverage:timeout:" .. argv[1], 3) end
    return r.stdout or ""
end
local function lines(s)
    local t = {}
    for l in s:gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end
local function sort_u(list)
    if #list == 0 then return {} end
    return lines(run({ "sort", "-u" }, table.concat(list, "\n") .. "\n"))
end

-- The three scans, with the .sh's exact patterns and include/exclude sets.
local yaml = run({ "grep", "-rnE", '^[[:space:]]*(#|-[[:space:]]*")[[:space:]]*@trace[[:space:]]+spec:',
    "--include=*.yaml", "--include=*.yml", "--exclude-dir=.claude", "--exclude-dir=.git",
    "--exclude-dir=plan", "--exclude-dir=target", "--exclude-dir=target-musl", "." })
local md = run({ "grep", "-rnE", "^[[:space:]]*(<!--[[:space:]]*)?@trace[[:space:]]+spec:",
    "--include=*.md", "--exclude-dir=.claude", "--exclude-dir=.git", "--exclude-dir=plan",
    "--exclude-dir=changes", "--exclude-dir=target", "--exclude-dir=target-musl",
    "--exclude-dir=node_modules", "." })
local src = run({ "grep", "-rn", "@trace", "--include=*.rs", "--include=*.sh", "--include=*.toml",
    "--include=*.nix", "--include=*.ps1", "--include=Containerfile*", "--exclude-dir=.claude",
    "--exclude-dir=.git", "--exclude-dir=target", "--exclude-dir=target-musl", "." })

-- The awk stage: one {spec, path, lineno} per spec token; a spec:a/b token counts against "a"
-- and the "/b" is consumed, exactly as awk's match() of spec:X(/Y)? consumed it.
local entries = {}
for _, l in ipairs(lines(src .. "\n" .. yaml .. "\n" .. md)) do
    if l:find("spec:", 1, true) then
        local path, lineno, ann = l:match("^([^:]*):([^:]*):(.*)$")
        if path then
            path = path:gsub("^%./", "")
            local pos = 1
            while true do
                local s, e, tok = ann:find("spec:([%w_%-]+)", pos)
                if not s then break end
                local _, e2 = ann:find("^/[%w_%-]+", e + 1)
                entries[#entries + 1] = { tok, path, lineno }
                pos = (e2 or e) + 1
            end
        end
    end
end

local annotations = #entries
local fileset, files, names = {}, 0, {}
for _, en in ipairs(entries) do
    if not fileset[en[2]] then fileset[en[2]] = true; files = files + 1 end
    names[#names + 1] = en[1]
end
local unique_specs = sort_u(names)
local specs = #unique_specs

-- Resolve each referenced spec: active, in-flight change, or archived change.
local change_set, archive_set
local function sets()
    if change_set then return end
    change_set, archive_set = {}, {}
    local function second_last(p) return p:match("([^/]+)/[^/]+$") end
    for _, p in ipairs(lines(run({ "find", "openspec/changes", "-maxdepth", "4", "-path", "*/specs/*/spec.md",
            "!", "-path", "*/archive/*" }))) do
        local n = second_last(p); if n then change_set[n] = true end
    end
    for _, p in ipairs(lines(run({ "find", "openspec/changes/archive", "-path", "*/specs/*/spec.md" }))) do
        local n = second_last(p); if n then archive_set[n] = true end
    end
end
local function is_file(p) return proc.run({ argv = { "test", "-f", p }, cwd = ROOT, timeout_ms = 10000 }).code == 0 end
local ghosts, traced = {}, 0
for _, name in ipairs(unique_specs) do
    local found = is_file("openspec/specs/" .. name .. "/spec.md")
    if not found then sets(); found = change_set[name] or archive_set[name] end
    if found then traced = traced + 1 else ghosts[#ghosts + 1] = name end
end
local ghost = #ghosts

if MODE == "summary" then
    print(string.format("trace_coverage: specs=%d traced=%d ghost=%d annotations=%d files=%d",
        specs, traced, ghost, annotations, files))
    verdict.emit("ok:trace-coverage:ghost=" .. ghost, 0)
elseif MODE == "json" then
    local q = {}
    for i, g in ipairs(ghosts) do q[i] = '"' .. g .. '"' end
    print(string.format('{"specs":%d,"traced":%d,"ghost":%d,"annotations":%d,"files":%d,"ghost_specs":[%s]}',
        specs, traced, ghost, annotations, files, table.concat(q, ",")))
    verdict.emit("ok:trace-coverage:json:ghost=" .. ghost, 0)
elseif MODE == "ghosts" then
    if ghost == 0 then
        print("ok: no ghost traces")
        verdict.emit("ok:trace-coverage:no-ghosts", 0)
    end
    print("ghost-traces: " .. ghost .. " spec(s) referenced by @trace do not exist")
    for _, g in ipairs(ghosts) do
        print("  spec:" .. g)
        for _, en in ipairs(entries) do
            if en[1] == g then print("    " .. en[2] .. ":" .. en[3]) end
        end
    end
    print("REMEDY: create the spec, archive the change that defines it, or delete the annotation.")
    verdict.emit("violation:trace-coverage:ghosts=" .. ghost, 1)
end

-- --gate
local base = {}
local ok_b, body = pcall(fs.read, ROOT .. "/" .. BASELINE_FILE)
if ok_b and body then
    for _, l in ipairs(lines(body)) do
        if not l:match("^%s*#") and not l:match("^%s*$") then base[#base + 1] = l end
    end
end
local baseline = sort_u(base)
local current = sort_u(ghosts)
local in_base, in_cur = {}, {}
for _, b in ipairs(baseline) do in_base[b] = true end
for _, c in ipairs(current) do in_cur[c] = true end
local introduced, fixed = {}, {}
for _, c in ipairs(current) do if not in_base[c] then introduced[#introduced + 1] = c end end
for _, b in ipairs(baseline) do if not in_cur[b] then fixed[#fixed + 1] = b end end
-- `printf '  spec:%s\n' $list` word-splits each entry; a baseline line with a space in it
-- printed one row per word, and so does this.
local function rows(list)
    for _, v in ipairs(list) do for w in v:gmatch("%S+") do print("  spec:" .. w) end end
end
if #introduced > 0 then
    print("ghost-trace-gate: NEW ghost trace(s) introduced — a spec was referenced that does not exist:")
    rows(introduced)
    print("  REMEDY: create the spec, archive the change defining it, or delete the annotation.")
end
if #fixed > 0 then
    print("ghost-trace-gate: baseline is STALE — these are no longer ghosts and must be removed from " .. BASELINE_FILE .. ":")
    rows(fixed)
    print("  The baseline may only shrink. Prune it in the same commit that fixed them.")
end
if #introduced == 0 and #fixed == 0 then
    verdict.emit("ok:ghost-trace-gate baseline=" .. #baseline .. " current=" .. ghost, 0)
end
verdict.emit("violation:ghost-trace-gate:introduced=" .. #introduced .. ",stale=" .. #fixed, 1)
