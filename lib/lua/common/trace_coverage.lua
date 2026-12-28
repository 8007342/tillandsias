-- @trace spec:ci-release
--
-- common.trace_coverage — the trace-coverage scan and the ghost-trace ratchet, shared by
-- scripts/lua/trace-coverage.lua (the CLI that replaced scripts/trace-coverage.sh) and
-- scripts/lua/check-ghost-traces.lua (the preflight door), so both answer from one copy.
--
-- WHAT IS SCANNED, AND WHY (from the .sh this replaced, orders 625, 867-vd4z):
--   * source (.rs .sh .toml .nix .ps1 Containerfile*): every annotation line naming a spec.
--   * YAML and Markdown: ANCHORED annotations only. An annotation begins its line (after
--     indentation) as a comment, a quoted list item, or (Markdown) an HTML comment opener;
--     anything mid-line is prose ABOUT annotations, which yields malformed ids.
--   * Lua (2915-vcya): an annotation that begins a comment line. Lua fixtures quote invented
--     spec names in strings, and a quoted name is data.
--   * plan/ is excluded (the ledger is data and quotes deliberately missing ids), and so is
--     openspec/changes/ for Markdown (a proposal names the spec it WILL create).
-- Never begin a comment line here with the literal annotation marker: a
-- documentation line that LOOKS like an annotation is how this scan once invented five ghosts.
--
-- THE RATCHET. gate() compares the ghosts against openspec/ghost-trace-baseline.txt and fails
-- in both directions: a ghost not in the baseline was introduced, and a baseline entry that is
-- no longer a ghost was fixed without pruning the baseline. The baseline may only shrink.
--
-- Tool choice is the .sh's: `grep`, `find` and `sort` from PATH, `sort -u` for every order the
-- .sh printed, so listings come out in the host sort's order exactly as before.

local M = {}
M.BASELINE_FILE = "openspec/ghost-trace-baseline.txt"

local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end

-- run(root, argv, stdin) -> stdout, or nil and a reason when the tool did not finish.
local function run(root, argv, stdin)
    local r = proc.run({ argv = argv, cwd = root, stdin = stdin, timeout_ms = 600000 })
    if r.status == "timed_out" then return nil, argv[1] .. " timed out" end
    return r.stdout or ""
end
local function sort_u(root, list)
    if #list == 0 then return {} end
    local out, why = run(root, { "sort", "-u" }, table.concat(list, "\n") .. "\n")
    if not out then return nil, why end
    return lines(out)
end

-- scan(root) -> result table, or nil and a reason.
--   result: entries {{spec, path, lineno}...} (grep order), specs, traced, annotations,
--   files (counts), unique (sorted spec names), ghosts (sorted, as unique).
function M.scan(root)
    local yaml, md, src, why
    yaml, why = run(root, { "grep", "-rnE", '^[[:space:]]*(#|-[[:space:]]*")[[:space:]]*@trace[[:space:]]+spec:',
        "--include=*.yaml", "--include=*.yml", "--exclude-dir=.claude", "--exclude-dir=.git",
        "--exclude-dir=plan", "--exclude-dir=target", "--exclude-dir=target-musl", "." })
    if not yaml then return nil, why end
    md, why = run(root, { "grep", "-rnE", "^[[:space:]]*(<!--[[:space:]]*)?@trace[[:space:]]+spec:",
        "--include=*.md", "--exclude-dir=.claude", "--exclude-dir=.git", "--exclude-dir=plan",
        "--exclude-dir=changes", "--exclude-dir=target", "--exclude-dir=target-musl",
        "--exclude-dir=node_modules", "." })
    if not md then return nil, why end
    src, why = run(root, { "grep", "-rn", "@trace", "--include=*.rs", "--include=*.sh", "--include=*.toml",
        "--include=*.nix", "--include=*.ps1", "--include=Containerfile*", "--exclude-dir=.claude",
        "--exclude-dir=.git", "--exclude-dir=target", "--exclude-dir=target-musl", "." })
    if not src then return nil, why end

    local lua
    lua, why = run(root, { "grep", "-rnE", "^[[:space:]]*--+[[:space:]]*@trace[[:space:]]", "--include=*.lua",
        "--exclude-dir=.claude", "--exclude-dir=.git", "--exclude-dir=plan", "--exclude-dir=target",
        "--exclude-dir=target-musl", "--exclude-dir=node_modules", "." })
    if not lua then return nil, why end

    -- One {spec, path, lineno} per spec token. A spec:a/b token counts against "a" and its
    -- "/b" is consumed, as the .sh's awk match() of spec:X(/Y)? consumed it.
    local entries = {}
    for _, l in ipairs(lines(src .. "\n" .. yaml .. "\n" .. md .. "\n" .. lua)) do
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

    local seen, files, names = {}, 0, {}
    for _, en in ipairs(entries) do
        if not seen[en[2]] then seen[en[2]] = true; files = files + 1 end
        names[#names + 1] = en[1]
    end
    local unique
    unique, why = sort_u(root, names)
    if not unique then return nil, why end

    -- Resolve: active spec first (a file test), then in-flight change, then archived change.
    local change_set, archive_set
    local function sets()
        if change_set then return end
        change_set, archive_set = {}, {}
        local function second_last(p) return p:match("([^/]+)/[^/]+$") end
        for _, p in ipairs(lines(run(root, { "find", "openspec/changes", "-maxdepth", "4", "-path",
                "*/specs/*/spec.md", "!", "-path", "*/archive/*" }))) do
            local n = second_last(p); if n then change_set[n] = true end
        end
        for _, p in ipairs(lines(run(root, { "find", "openspec/changes/archive", "-path", "*/specs/*/spec.md" }))) do
            local n = second_last(p); if n then archive_set[n] = true end
        end
    end
    local ghosts, traced = {}, 0
    for _, name in ipairs(unique) do
        local found = proc.run({ argv = { "test", "-f", "openspec/specs/" .. name .. "/spec.md" },
            cwd = root, timeout_ms = 10000 }).code == 0
        if not found then sets(); found = change_set[name] or archive_set[name] end
        if found then traced = traced + 1 else ghosts[#ghosts + 1] = name end
    end
    return { entries = entries, unique = unique, ghosts = ghosts, specs = #unique, traced = traced,
        annotations = #entries, files = files }
end

-- gate(root, ghosts) -> { ok = bool, lines = {...}, baseline = n, introduced = n, stale = n },
-- or nil and a reason. `lines` is exactly what the .sh's --gate printed.
function M.gate(root, ghosts)
    local base = {}
    local ok_b, body = pcall(fs.read, root .. "/" .. M.BASELINE_FILE)
    if ok_b and body then
        for _, l in ipairs(lines(body)) do
            if not l:match("^%s*#") and not l:match("^%s*$") then base[#base + 1] = l end
        end
    end
    local baseline, current, why
    baseline, why = sort_u(root, base)
    if not baseline then return nil, why end
    current, why = sort_u(root, ghosts)
    if not current then return nil, why end
    local in_base, in_cur = {}, {}
    for _, b in ipairs(baseline) do in_base[b] = true end
    for _, c in ipairs(current) do in_cur[c] = true end
    local introduced, fixed = {}, {}
    for _, c in ipairs(current) do if not in_base[c] then introduced[#introduced + 1] = c end end
    for _, b in ipairs(baseline) do if not in_cur[b] then fixed[#fixed + 1] = b end end
    local out = {}
    -- The .sh's `printf '  spec:%s\n' $list` word-split each entry; so does this.
    local function rows(list)
        for _, v in ipairs(list) do for w in v:gmatch("%S+") do out[#out + 1] = "  spec:" .. w end end
    end
    if #introduced > 0 then
        out[#out + 1] = "ghost-trace-gate: NEW ghost trace(s) introduced — a spec was referenced that does not exist:"
        rows(introduced)
        out[#out + 1] = "  REMEDY: create the spec, archive the change defining it, or delete the annotation."
    end
    if #fixed > 0 then
        out[#out + 1] = "ghost-trace-gate: baseline is STALE — these are no longer ghosts and must be removed from "
            .. M.BASELINE_FILE .. ":"
        rows(fixed)
        out[#out + 1] = "  The baseline may only shrink. Prune it in the same commit that fixed them."
    end
    local ok = #introduced == 0 and #fixed == 0
    if ok then out[#out + 1] = "ok:ghost-trace-gate baseline=" .. #baseline .. " current=" .. #ghosts end
    return { ok = ok, lines = out, baseline = #baseline, introduced = #introduced, stale = #fixed }
end

return M
