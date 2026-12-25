#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:829-dkuc, order:1166-99mk, order:1167-ga24, order:1168-bbbe, order:1169-zw44, spec:ci-release
-- @env DEAD_ENV_ROOT
--
-- check-dead-env-branches.lua — name the project-prefixed environment variables
-- that live code READS and nothing anywhere ASSIGNS or DOCUMENTS.
-- (Port of scripts/check-dead-env-branches.sh, order 2712-rx5c; same classes,
-- same report line, same exit codes.)
--
-- WHY (829-dkuc criterion 1). A branch guarded by a variable nothing sets is
-- unreachable code wearing a feature flag's costume; only the corpus-wide
-- read/assign/document reconciliation exposes them.
--
-- CLASSIFICATION (mechanical; the sweep judges, this detects):
--   READ        a $-expansion or env::var read in live lines of scripts/ images/
--               crates/ build.sh. A Rust read whose statement carries a nonempty
--               .unwrap_or(...) / .unwrap_or_else(...) default is a TUNABLE, as
--               is a shell read whose every expansion carries a nonempty default.
--   ASSIGNED    NAME= / export NAME / .env("NAME" / set_var("NAME" /
--               any-receiver .set("NAME" / -e|--env NAME= / $(NAME=... cmd),
--               anywhere in those trees (fixtures count: a var a test sets is a seam)
--   DOCUMENTED  on a #, ///, or //! comment line in those trees, or in
--               methodology/ docs/ skills/ openspec/ prose (.md .yaml .yml).
--               plan/ is excluded: a record about a variable is not a seam.
--   DEAD        READ in a gating shape, never ASSIGNED, never DOCUMENTED
-- A file with this detector's basename never counts its own comment lines as a
-- read or as documentation (1169-zw44): an example it quotes must be able to clear.
-- This file never spells a full variable name, so it cannot read or document one.
--
-- A SWEEP INPUT, not a build gate (exit 1 on findings feeds the 829-dkuc sweep).
--
-- Output: findings and their evidence on stderr; on stdout the .sh's line
--   dead-env-branches: total=<n> unassigned=<n> dead=<n> verdict=(ok|dead-branches-found)
-- then one closing verdict line the runner's grammar allows:
--   ok:dead-env-branches:<total> checked (exit 0) | violation:dead-env-branches:<dead> (exit 1)
--
-- Seams: DEAD_ENV_ROOT overrides the scan root; --self-test runs the planted
-- fixture's negative and positive controls.
--
-- Usage: tillandsias-plan script run scripts/lua/check-dead-env-branches.lua [-- --self-test]

local SELF = "check-dead-env-branches.lua"
local PRE = "TILLANDSIAS" .. "_"
local NAME_RE = PRE .. "[A-Z0-9_]+"

local function is_abs(p) return p:sub(1, 1) == "/" or p:find("^%a:[/\\]") ~= nil end
local function read(p)
    if is_abs(p) then
        local r = proc.run({ argv = { "cat", p }, timeout_ms = 30000 })
        return r.code == 0 and (r.stdout or "") or ""
    end
    local ok, s = pcall(fs.read, p)
    return ok and s or ""
end
local function lines(s) local t = {} for l in (s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end return t end
local function grep(args)
    local argv = { "grep" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 300000 }).stdout or ""
end
local function find_files(dirs, name)
    local argv = { "find" }
    for _, d in ipairs(dirs) do argv[#argv + 1] = d end
    for _, a in ipairs({ "-name", name, "-type", "f" }) do argv[#argv + 1] = a end
    local out = {}
    for l in (proc.run({ argv = argv, timeout_ms = 120000 }).stdout or ""):gmatch("[^\n]+") do out[#out + 1] = l end
    table.sort(out)
    return out
end
-- Every full variable name in s, into set.
local function names_into(set, s)
    for n in s:gmatch(PRE .. "[A-Z0-9_]+") do set[n] = true end
end
local function sorted(set) local t = {} for k in pairs(set) do t[#t + 1] = k end table.sort(t) return t end

-- The scan: returns { line = <report line>, dead = {names}, err = {stderr lines}, code = 0|1|2 }.
local function scan(ROOT)
    local dirs = {}
    for _, d in ipairs({ "scripts", "images", "crates" }) do
        if proc.run({ argv = { "test", "-d", ROOT .. "/" .. d }, timeout_ms = 10000 }).code == 0 then dirs[#dirs + 1] = ROOT .. "/" .. d end
    end
    if proc.run({ argv = { "test", "-f", ROOT .. "/build.sh" }, timeout_ms = 10000 }).code == 0 then dirs[#dirs + 1] = ROOT .. "/build.sh" end
    if #dirs == 0 then return { line = "dead-env-branches: total=0 unassigned=0 dead=0 verdict=ok", dead = {}, err = {}, code = 2 } end
    local function with_dirs(args)
        local a = {}
        for _, x in ipairs(args) do a[#a + 1] = x end
        for _, d in ipairs(dirs) do a[#a + 1] = d end
        return a
    end
    local rs_files = find_files(dirs, "*.rs")

    -- READS: $NAME / ${NAME / env::var("NAME / env::var(&"NAME on lines, this
    -- detector's own comment lines excluded (1169-zw44).
    local reads = {}
    names_into(reads, grep(with_dirs({ "-rhoE", "(\\$\\{?|env::var\\(&?\")" .. NAME_RE, "--exclude=" .. SELF })))
    for _, f in ipairs(find_files(dirs, SELF)) do
        for _, l in ipairs(lines(read(f))) do
            if not (l:match("^%s*#") or l:match("^%s*%-%-")) then
                local pos = 1
                while true do
                    local s, e = l:find(PRE .. "[A-Z0-9_]+", pos)
                    if not s then break end
                    local before = l:sub(1, s - 1)
                    if before:match("%$$") or before:match("%${$") or before:match('env::var%(&?"$') then
                        reads[l:sub(s, e)] = true
                    end
                    pos = e + 1
                end
            end
        end
    end

    -- GATING: the shapes that do nothing until something sets them.
    local gating = {}
    names_into(gating, grep(with_dirs({ "-rhoE", "\\$\\{" .. NAME_RE .. "(:-)?\\}" })))
    names_into(gating, grep(with_dirs({ "-rhoE", "\\$\\{" .. NAME_RE .. ":\\+" })))
    names_into(gating, grep(with_dirs({ "-rhoE", "\\$" .. NAME_RE })))
    -- Rust: each statement joined (cut at the first `;` or 8 lines), a candidate
    -- unless it carries a NONEMPTY .unwrap_or( / .unwrap_or_else( default (1167-ga24).
    local function rust_stmt(buf)
        if buf:find('env::var%(&?"' .. PRE .. "[A-Z0-9_]+\"")
            and not (buf:find("%.unwrap_or%([^)]") or buf:find("%.unwrap_or_else%([^)]")) then
            names_into(gating, buf)
        end
    end
    -- ASSIGNS
    local assigns = {}
    names_into(assigns, grep(with_dirs({ "-rhoE",
        "(^|[^A-Z0-9_$@{\"'])(export +)?" .. NAME_RE .. "=|\\.env\\(\\s*\"" .. NAME_RE .. "\"|set_var\\(\\s*\"" .. NAME_RE ..
        "\"|\\.set\\(\\s*\"" .. NAME_RE .. "\"|(-e|--env) +" .. NAME_RE .. "=|\"" .. NAME_RE .. "=" })))
    local function setter(l)
        return l:find('set_var%(%s*"' .. PRE .. "[A-Z0-9_]+\"") or l:find('%.env%(%s*"' .. PRE .. "[A-Z0-9_]+\"")
            or l:find('%.set%(%s*"' .. PRE .. "[A-Z0-9_]+\"")
    end
    for _, f in ipairs(rs_files) do
        local src = lines(read(f))
        if src[#src] == "" then src[#src] = nil end
        local buf, n = "", 0
        local joined, prev = false, ""
        for _, l in ipairs(src) do
            buf = (buf == "" and l or (buf .. " " .. l)); n = n + 1
            if l:find(";", 1, true) or n >= 8 then rust_stmt(buf); buf, n = "", 0 end
            -- rustfmt splits a setter from its string argument: join one line forward.
            if joined then
                if setter(prev .. l) then names_into(assigns, prev .. l) end
                joined = false
            end
            if l:find("set_var%($") or l:find("%.env%($") or l:find("%.set%($") then
                prev, joined = l, true
            elseif setter(l) then
                names_into(assigns, l)
            end
        end
        if buf ~= "" then rust_stmt(buf) end
    end

    -- DOCS: comment lines (#, ///, //!) in the scan trees, this detector's own
    -- excluded, plus prose in .md/.yaml/.yml.
    local docs = {}
    local pat = "^[[:space:]]*(#|//[!/]).*" .. NAME_RE
    local listed = grep(with_dirs({ "-rlE", pat, "--exclude=" .. SELF }))
    local files = {}
    for f in listed:gmatch("[^\n]+") do files[#files + 1] = f end
    if #files > 0 then
        local a = { "-hE", pat }
        for _, f in ipairs(files) do a[#a + 1] = f end
        names_into(docs, grep(a))
    end
    local doc_sources = {}
    for _, d in ipairs(dirs) do doc_sources[#doc_sources + 1] = d end
    for _, d in ipairs({ "methodology", "docs", "skills", "openspec" }) do
        if proc.run({ argv = { "test", "-d", ROOT .. "/" .. d }, timeout_ms = 10000 }).code == 0 then doc_sources[#doc_sources + 1] = ROOT .. "/" .. d end
    end
    local a = { "-rhoE", NAME_RE, "--include=*.md", "--include=*.yaml", "--include=*.yml" }
    for _, d in ipairs(doc_sources) do a[#a + 1] = d end
    names_into(docs, grep(a))

    local total, unassigned, dead, tunable, dead_list = 0, 0, 0, 0, {}
    for _, v in ipairs(sorted(reads)) do
        total = total + 1
        if not assigns[v] then
            unassigned = unassigned + 1
            if not docs[v] then
                if not gating[v] then tunable = tunable + 1
                else dead = dead + 1; dead_list[#dead_list + 1] = v end
            end
        end
    end
    local err = {}
    if dead > 0 then
        err[#err + 1] = "(excluded: " .. tunable .. " undocumented tunable(s) whose every read carries a nonempty default — live either way)"
        err[#err + 1] = "dead branches — READ in a gating shape, ASSIGNED nowhere, DOCUMENTED nowhere:"
        for _, v in ipairs(dead_list) do
            err[#err + 1] = "  " .. v
            -- THE EVIDENCE MUST BE FOR THIS VARIABLE (829-dkuc): anchored on a
            -- trailing non-name character or end of line, comment lines skipped.
            local shown = 0
            for l in grep(with_dirs({ "-rnE", v .. "([^A-Z0-9_]|$)" })):gmatch("[^\n]+") do
                if not l:match("^[^:]+:%d+:%s*#") then
                    err[#err + 1] = "    " .. l
                    shown = shown + 1
                    if shown == 2 then break end
                end
            end
        end
    end
    local verdict_word = dead > 0 and "dead-branches-found" or "ok"
    return {
        line = "dead-env-branches: total=" .. total .. " unassigned=" .. unassigned .. " dead=" .. dead .. " verdict=" .. verdict_word,
        dead = dead_list, err = err, code = dead > 0 and 1 or 0, total = total, ndead = dead,
    }
end

if arg[1] == "--self-test" then
    local F = require("common.fixture")
    local K = F.new("dead-env-selftest")
    local d = K:scratch()
    fs.mkdir(d.rel .. "/scripts"); fs.mkdir(d.rel .. "/crates")
    -- Names are COMPOSED so this file never spells one.
    local P = PRE .. "SELFTEST"
    fs.write(d.rel .. "/scripts/fixture.sh", table.concat({
        "#!/usr/bin/env bash",
        'if [ -n "${' .. P .. '_DEAD_VAR:-}" ]; then', "    echo unreachable", "fi",
        P .. "_LIVE_VAR=1",
        'if [ -n "${' .. P .. '_LIVE_VAR:-}" ]; then', "    echo reachable", "fi",
        "# " .. P .. "_DOC_VAR is a documented fixture seam.",
        'if [ -n "${' .. P .. '_DOC_VAR:-}" ]; then', "    echo documented", "fi",
        'tune="${' .. P .. '_TUNE_VAR:-fallback}"', 'echo "$tune"',
        P .. "_PFX_SUFFIX=1", 'echo "$' .. P .. '_PFX_SUFFIX"',
        'if [ -n "${' .. P .. '_PFX:-}" ]; then', "    echo prefixdead", "fi",
        '_got="$(' .. P .. '_ENVPFX_VAR=1 true)"',
        'if [ -n "${' .. P .. '_ENVPFX_VAR:-}" ]; then', "    echo envpfx", "fi", "" }, "\n"))
    fs.write(d.rel .. "/crates/fixture.rs", table.concat({
        "// " .. P .. "_RUST_DEAD_VAR: read, no default, no assignment, no doc.",
        "fn selftest_rust_dead() {", '    let _ = std::env::var("' .. P .. '_RUST_DEAD_VAR");', "}", "",
        "// nonempty default -> tunable, not a dead-branch candidate.",
        "fn selftest_rust_tunable() {", '    let _ = std::env::var("' .. P .. '_RUST_TUNABLE_VAR")',
        '        .unwrap_or_else(|_| "fallback".to_string());', "}", "",
        "/// documents " .. P .. "_RUST_DOC_ONLY_VAR, read below, assigned nowhere.",
        "fn selftest_rust_doc_only() {", '    let _ = std::env::var("' .. P .. '_RUST_DOC_ONLY_VAR");', "}", "",
        "// names " .. P .. "_RUST_PLAINCOMMENT_VAR in a plain, non-doc comment.",
        "fn selftest_rust_plaincomment() {", '    let _ = std::env::var("' .. P .. '_RUST_PLAINCOMMENT_VAR");', "}", "",
        "fn selftest_rust_wrapset() {", '    let _ = std::env::var("' .. P .. '_RUST_WRAPSET_VAR");',
        '    restore.set("' .. P .. '_RUST_WRAPSET_VAR", "1");', "}", "" }, "\n"))
    -- A file with this detector's basename quoting a variable in its comments
    -- (both comment styles): the quote must be invisible (1169-zw44).
    fs.write(d.rel .. "/scripts/" .. SELF, table.concat({
        "-- Mimics this detector's own explanatory-comment shape: quoting a",
        "-- variable as an example, e.g. `${" .. P .. "_SELFQUOTE_VAR:-}`.",
        "# and in a shell comment: `${" .. P .. "_SELFQUOTE_VAR:-}`.", "" }, "\n"))
    local r = scan(d.abs)
    local all = r.line .. "\n" .. table.concat(r.err, "\n")
    local fails = {}
    local function need(cond, what) if not cond then fails[#fails + 1] = what end end
    local function has(s) return all:find(s, 1, true) ~= nil end
    need(r.code == 1, "planted dead var must exit 1, got " .. r.code)
    need(has(P .. "_DEAD_VAR"), "planted dead var not named")
    need(not has(P .. "_LIVE_VAR"), "assigned var wrongly reported")
    need(not has(P .. "_DOC_VAR"), "documented var wrongly reported")
    need(not has(P .. "_TUNE_VAR"), "nonempty-default tunable wrongly reported")
    local ev = {}
    for k, l in ipairs(r.err) do
        if l == "  " .. P .. "_PFX" then ev = { r.err[k + 1] or "", r.err[k + 2] or "" } end
    end
    local evs = table.concat(ev, "\n")
    need(evs:find(P .. "_PFX:-", 1, true) ~= nil, "prefix-dead var's evidence omits its own gating read: " .. evs)
    need(evs:find(P .. "_PFX_SUFFIX=", 1, true) == nil, "evidence cites a DIFFERENT variable's line: " .. evs)
    need(not has(P .. "_ENVPFX_VAR"), "$(VAR=1 cmd) env-prefix assignment not recognized")
    need(not has(P .. "_RUST_TUNABLE_VAR"), "rust env::var with nonempty default wrongly reported dead")
    need(has(P .. "_RUST_DEAD_VAR"), "rust env::var with no default wrongly spared")
    need(not has(P .. "_RUST_DOC_ONLY_VAR"), "rust /// doc comment not recognized as DOCUMENTED")
    need(has(P .. "_RUST_PLAINCOMMENT_VAR"), "plain // comment wrongly treated as documentation")
    need(not has(P .. "_RUST_WRAPSET_VAR"), "wrapper .set(\"VAR\", ...) not recognized as ASSIGNED")
    need(not has(P .. "_SELFQUOTE_VAR"), "self-referential comment manufactured a phantom read")
    need(has("dead=4 verdict=dead-branches-found"), "wrong verdict line: " .. r.line)
    K:cleanup()
    if #fails > 0 then
        for _, f in ipairs(fails) do out.line("SELF-TEST FAIL: " .. f) end
        verdict.emit("violation:dead-env-branches-self-test:" .. #fails, 1)
    end
    out.line("SELF-TEST PASS: dead named, assigned/documented/tunable spared, env-prefix/rust-default/rust-doc/wrapper-set/self-quote shapes covered, evidence anchored")
    verdict.emit("ok:dead-env-branches-self-test:14 controls", 0)
end

local ROOT = env.get("DEAD_ENV_ROOT")
if not ROOT or ROOT == "" then
    ROOT = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }).stdout or "")
end
local r = scan(ROOT)
for _, l in ipairs(r.err) do log.raw(l) end
out.line(r.line)
if r.code == 2 then verdict.emit("could-not-run:dead-env-branches:no-scan-dirs", 2) end
if r.code == 1 then verdict.emit("violation:dead-env-branches:" .. r.ndead, 1) end
verdict.emit("ok:dead-env-branches:" .. r.total .. " checked", 0)
