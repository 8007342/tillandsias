#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:1441-myz3, order:1247-amcu, order:2896-6x5s
-- @env PATH HOME XDG_CACHE_HOME OPENSPEC_PIN_NPM OPENSPEC_PIN_CACHE
-- @env-profile net-egress
--
-- openspec-pin.lua — the project's ONE openspec CLI version, and the only
-- sanctioned way to move the generated /opsx command/skill sets forward
-- (openspec/changes/openspec-cli-version-pin). Ported from openspec-pin.sh.
--
-- WHY. The repo recorded no openspec version, every forge launch refreshed the
-- CLI to @latest, and each openspec release first appeared as tracked-file dirt
-- at launch; trunk ended up holding three generator versions at once. Now
-- openspec/cli-version is the record: forges install exactly it
-- (ensure_openspec_pinned, images/default/lib-common.sh), and the coordinator
-- moves it deliberately with `bump`, which regenerates every configured tool in
-- ONE commit.
--
-- Usage: tillandsias-plan script run scripts/lua/openspec-pin.lua -- <command>
--   pin              print the pinned version
--   check            is npm's latest newer than the pin?
--   drift            does every tracked generatedBy match the pin, and is every
--                    local note of openspec/cli-overlay.md in its file?
--   install [V]      install V (default: pin) into a version-keyed cache and
--                    print the binary
--   bump [--to V]    install V (default: npm latest), run `openspec update
--                    --force` with an ISOLATED openspec config, put the local
--                    notes back, write the pin, verify; never commits
--
-- Verdicts (the last stdout line; detail on stderr):
--   pin:     <version>, then ok:openspec-pin:<version>          0
--   check:   ok:openspec-pin-current:<pin>                      0
--            due:openspec-bump:<pin>-><latest>                  1
--            unknown:openspec-latest:<reason>                   2
--   drift:   ok:openspec-generated-matches-pin:<pin>:<n>        0
--            drift:openspec-generated:<pin>:<n>                 1
--   install: <path to openspec>, then ok:openspec-installed:<V> 0
--            refused:openspec-install:<V>:<reason>              1
--   bump:    ok:openspec-bumped:<old>-><new>:<n>-paths          0  commit it as ONE change
--            blocked:openspec-bump-review:<old>-><new>:<reason> 3  tree left for review
--            refused:openspec-bump:<reason>                     1  nothing changed
--   any:     refused:openspec-overlay:malformed                 1
--   absent:openspec-pin (2) from all but `install V` and `bump` when no pin exists.
-- The .sh exited 4 for absent, 5 for due, 3 for drift and 6 for review, and said
-- `bumped:` and `review:`; the script runner allows none of those pairs.
--
-- The isolated config matters: `openspec update` reads a per-machine global
-- profile ($XDG_CONFIG_HOME/openspec/config.json). From an empty config it
-- derives the profile from the workflows already committed, so the output
-- depends on the repo alone.

local PKG = "@fission-ai/openspec"
local function setting(name, default)
    local v = env.get(name) or ""
    return v ~= "" and v or default
end
local NPM = setting("OPENSPEC_PIN_NPM", "npm")

local function run(argv, opts)
    opts = opts or {}
    local r = proc.run{ argv = argv, cwd = opts.cwd, env = opts.env, stdin = "", timeout_ms = opts.timeout_ms or 60000 }
    return r.stdout or "", r.status == "exited" and r.code or -1, r.stderr or ""
end
local ROOT = text.trim((run{ "git", "rev-parse", "--show-toplevel" }))
if ROOT == "" then verdict.emit("unknown:openspec-pin:not-a-git-repo", 2) end
local CACHE_ROOT = setting("OPENSPEC_PIN_CACHE",
    setting("XDG_CACHE_HOME", (env.get("HOME") or "") .. "/.cache") .. "/tillandsias/openspec-pinned")
-- Scratch is under target/ (ignored): the runner deletes trees only in the workspace.
local SCRATCH = ROOT .. "/target/openspec-pin." .. time.now_ms() .. "." .. math.random(100000, 999999)
local function clean() run{ "rm", "-rf", SCRATCH } end

-- 1247-amcu: every refusal says why it refused and what would clear it.
local function refuse(line, why, remedy)
    clean()
    log.raw("  why: " .. why .. "\n  remedy: " .. remedy)
    verdict.emit(line, 1)
end

-- Tracked generated skill files carry `generatedBy: "<version>"`; command and
-- prompt files do not, so the skills are the version witnesses. Every harness
-- locus the CLI writes to, including .agents/ (codex since 1.13.x).
local LOCI = { ".agents", ".claude", ".codex", ".gemini", ".github", ".opencode" }

local function is_version(v) return v:find("^%d[%d.]*$") ~= nil and not v:find("..", 1, true) and v:sub(-1) ~= "." end
-- Numeric per field, so 1.9.0 is before 1.10.0.
local function version_lt(a, b)
    local function fields(v) local t = {}; for n in v:gmatch("%d+") do t[#t + 1] = tonumber(n) end; return t end
    local x, y = fields(a), fields(b)
    for i = 1, math.max(#x, #y) do
        local p, q = x[i] or 0, y[i] or 0
        if p ~= q then return p < q end
    end
    return false
end
local function read_pin()
    local o, c = run{ "cat", ROOT .. "/openspec/cli-version" }
    local v = o:gsub("%s", "")
    return c == 0 and is_version(v) and v or nil
end
local function need_pin()
    local v = read_pin()
    if not v then verdict.emit("absent:openspec-pin", 2) end
    return v
end
local function last_word(s)
    local l = text.lines(text.trim(s))
    return ((l[#l] or ""):gsub("%s", ""))
end
local function latest_version()
    local o, c = run({ NPM, "view", PKG, "version" }, { timeout_ms = 120000 })
    local v = last_word(o)
    return c == 0 and is_version(v) and v or nil
end

-- LOCAL NOTES. `openspec update` rewrites every generated file whole, so a note
-- added to one by hand is lost at the next bump (the 1878-2cwt disk-preflight
-- note, 2896-6x5s). openspec/cli-overlay.md keeps them beside the pin:
--     <!-- overlay: <generated file> -->
--     <the note>
--     <!-- /overlay -->
local function overlays()
    local o = (run{ "cat", ROOT .. "/openspec/cli-overlay.md" }):gsub("\r", "")
    local t, opened = {}, select(2, ("\n" .. o):gsub("\n<!%-%- overlay:", ""))
    for path, note in ("\n" .. o):gmatch("\n<!%-%- overlay: (%S+) %-%->\n(.-)\n<!%-%- /overlay %-%->") do
        if not note:find("<!-- overlay:", 1, true) then t[#t + 1] = { path = path, note = note } end
    end
    if #t ~= opened then
        refuse("refused:openspec-overlay:malformed", "openspec/cli-overlay.md opens " .. opened .. " blocks and " .. #t .. " of them are well formed, so a local note could be lost",
            "write each block as <!-- overlay: PATH -->, the note, <!-- /overlay -->, each marker alone on its line")
    end
    return t
end
local function has_note(body, note) return ("\n" .. body:gsub("\r", "") .. "\n"):find("\n" .. note .. "\n", 1, true) ~= nil end
-- Below the frontmatter, where the hand-written note was. A file that is gone or
-- has no frontmatter is left alone; drift() then names it.
local function apply_overlays()
    for _, v in ipairs(overlays()) do
        local body, c = run{ "cat", ROOT .. "/" .. v.path }
        if c == 0 and not has_note(body, v.note) then
            local _, e = body:find("^%-%-%-\r?\n.-\n%-%-%-\r?\n")
            if e then fs.write(v.path, body:sub(1, e) .. "\n" .. v.note .. "\n" .. body:sub(e + 1)) end
        end
    end
end

-- The number of tracked generated skills, and what disagrees: a skill not at
-- `pin`, or a file without its local note.
local function drift(pin)
    local argv = { "git", "-C", ROOT, "ls-files", "-z", "--" }
    for _, d in ipairs(LOCI) do argv[#argv + 1] = d .. "/skills/openspec-*/SKILL.md" end
    local o, c, err = run(argv)
    if c ~= 0 then log.raw(err); verdict.emit("could-not-run:openspec-drift:git-ls-files", 3) end
    local n, bad = 0, {}
    for f in o:gmatch("[^%z]+") do
        n = n + 1
        local v
        for _, l in ipairs(text.lines((run{ "cat", ROOT .. "/" .. f }))) do
            v = l:match('^%s*generatedBy:%s*"?([%d.]*)"?%s*$')
            if v then break end
        end
        if v ~= pin then bad[#bad + 1] = "  " .. f .. " generatedBy=" .. ((v or "") ~= "" and v or "none") end
    end
    for _, v in ipairs(overlays()) do
        if not has_note((run{ "cat", ROOT .. "/" .. v.path }), v.note) then bad[#bad + 1] = "  " .. v.path .. " lacks its note from openspec/cli-overlay.md" end
    end
    return n, bad
end

-- A version-keyed prefix, reused when present. `as` prefixes the refusal.
local function install(v, as)
    local dir = CACHE_ROOT .. "/" .. v
    local bin = dir .. "/node_modules/.bin/openspec"
    if select(2, run{ "test", "-x", bin }) == 0 then return bin end
    local function no(reason, why, remedy) refuse(as .. v .. ":" .. reason, why, remedy) end
    if select(2, run{ "mkdir", "-p", CACHE_ROOT }) ~= 0 then
        no("cache-unwritable", "the version-keyed install cache could not be created, so no pinned openspec can be installed",
            "make OPENSPEC_PIN_CACHE (or XDG_CACHE_HOME/tillandsias/openspec-pinned) writable, or point OPENSPEC_PIN_CACHE at a writable directory, then re-run")
    end
    if select(2, run{ "test", "-e", dir }) == 0 then
        no("cache-entry-broken", dir .. " exists but holds no runnable openspec, and this tool deletes nothing outside the checkout",
            "look at " .. dir .. ", remove it, then re-run")
    end
    local tmp = SCRATCH .. "/install"
    run{ "mkdir", "-p", tmp }
    local _, c = run({ NPM, "install", "--prefix", tmp, "--no-audit", "--no-fund", "--silent", PKG .. "@" .. v }, { timeout_ms = 900000 })
    if c ~= 0 then
        no("npm-install-failed", "npm could not install this openspec version, so nothing was put in the cache",
            "run npm install @fission-ai/openspec@<version> by hand to see npm's error (npm on PATH? registry reachable? version published?); OPENSPEC_PIN_NPM names the npm used")
    end
    local have = last_word((run{ tmp .. "/node_modules/.bin/openspec", "--version" }))
    if have ~= v then
        no("installed-reports-" .. (have ~= "" and have or "nothing"), "the installed binary reports a different version than the one asked for, so the install is not trusted",
            "re-run to reinstall cleanly; if it repeats, check that the version is published as itself (npm view @fission-ai/openspec versions)")
    end
    if select(2, run({ "mv", tmp, dir }, { timeout_ms = 300000 })) ~= 0 then
        no("cache-unwritable", "the finished install could not be moved to " .. dir, "make " .. CACHE_ROOT .. " writable, then re-run")
    end
    clean()
    return bin
end

local function changed_paths()
    local o, c, err = run{ "git", "-C", ROOT, "status", "--porcelain", "--untracked-files=all" }
    if c ~= 0 then clean(); log.raw(err); verdict.emit("could-not-run:openspec-bump:git-status", 3) end
    local t = {}
    for _, l in ipairs(text.lines(o)) do if l ~= "" then t[#t + 1] = l:sub(4) end end
    return t
end
-- Paths a bump may touch. Anything else changing is left for review.
local function in_surface(p)
    if p == "openspec/cli-version" then return true end
    for _, d in ipairs(LOCI) do if p:sub(1, #d + 1) == d .. "/" then return true end end
    return false
end

local function bump(args)
    local to, i = "", 2
    while args[i] do
        if args[i] ~= "--to" then
            refuse("refused:openspec-bump:unknown-argument:" .. args[i], "bump takes only --to <version>",
                "run openspec-pin.lua -- bump, or bump --to X.Y.Z")
        end
        to = args[i + 1] or ""
        i = i + 2
    end
    if #changed_paths() > 0 then
        refuse("refused:openspec-bump:dirty-tree", "bump regenerates every configured tool in one change, and a dirty tree would mix other edits into it",
            "commit or stash your changes (git status shows them), then re-run bump")
    end
    local old = read_pin() or "none"
    if to == "" then
        to = latest_version() or refuse("refused:openspec-bump:registry-unreachable", "npm's latest openspec version could not be read, and bump without --to needs it",
            "check that npm is on PATH and its registry is reachable, or pass bump --to X.Y.Z explicitly")
    end
    if not is_version(to) then
        refuse("refused:openspec-bump:not-a-version:" .. to, "the --to value is not a semver X.Y.Z",
            "pass bump --to X.Y.Z, for example the version npm view @fission-ai/openspec version prints")
    end
    overlays() -- malformed refuses here, before anything is written
    local bin = install(to, "refused:openspec-bump:openspec-install:")

    local cfg = SCRATCH .. "/config"
    run{ "mkdir", "-p", cfg }
    local o, rc, e = run({ bin, "update", "--force" }, { cwd = ROOT, timeout_ms = 900000, env = { XDG_CONFIG_HOME = cfg,
        OPENSPEC_TELEMETRY = "0", DO_NOT_TRACK = "1", OPENSPEC_NO_UPDATE_CHECK = "1", OPENSPEC_NO_AUTO_CONFIG = "1", NO_COLOR = "1" } })
    local said = text.lines(o .. "\n" .. e)
    clean()
    fs.write("openspec/cli-version", to .. "\n")
    local function review(reason) verdict.emit("blocked:openspec-bump-review:" .. old .. "->" .. to .. ":" .. reason, 3) end

    if rc ~= 0 then
        for _, l in ipairs(said) do if l ~= "" then log.raw("  update: " .. l) end end
        review("update-exit-" .. rc)
    end
    apply_overlays()
    local changed, stray = changed_paths(), false
    for _, p in ipairs(changed) do
        if not in_surface(p) then stray = true; log.raw("  outside the generated surface: " .. p) end
    end
    if stray then review("paths-outside-generated-surface") end
    -- The CLI keeps a superseded copy instead of overwriting it and says so:
    -- "Left 11 files in .codex/ that differ from the copy in .agents/".
    local orphan = false
    for _, l in ipairs(said) do
        local a, b = l:match("Left %d+ files in (%S*)/ that differ from the copy in (%S*)/")
        if a then orphan = true; log.raw("  superseded copy left by the CLI: " .. a .. " (superseded by " .. b .. ")") end
    end
    local _, bad = drift(to)
    for _, l in ipairs(bad) do log.raw(l) end
    if orphan or #bad > 0 then review("drift-or-superseded-copies") end
    verdict.emit("ok:openspec-bumped:" .. old .. "->" .. to .. ":" .. #changed .. "-paths", 0)
end

local args = arg or {}
local cmd = args[1] or ""
if cmd == "pin" then
    local pin = need_pin()
    out.line(pin)
    verdict.emit("ok:openspec-pin:" .. pin, 0)
elseif cmd == "check" then
    local pin, latest = need_pin(), latest_version()
    if not latest then verdict.emit("unknown:openspec-latest:registry-unreachable", 2) end
    if version_lt(pin, latest) then verdict.emit("due:openspec-bump:" .. pin .. "->" .. latest, 1) end
    verdict.emit("ok:openspec-pin-current:" .. pin, 0)
elseif cmd == "drift" then
    local pin = need_pin()
    local n, bad = drift(pin)
    for _, l in ipairs(bad) do log.raw(l) end
    if #bad > 0 then verdict.emit("drift:openspec-generated:" .. pin .. ":" .. #bad, 1) end
    verdict.emit("ok:openspec-generated-matches-pin:" .. pin .. ":" .. n, 0)
elseif cmd == "install" then
    local v = args[2] or ""
    if v == "" then v = need_pin() end
    if not is_version(v) then
        refuse("refused:openspec-install:" .. v .. ":not-a-version", "the version asked for is not a semver X.Y.Z",
            "pass a version like 1.13.2, or omit it to install the pin in openspec/cli-version")
    end
    out.line(install(v, "refused:openspec-install:"))
    verdict.emit("ok:openspec-installed:" .. v, 0)
elseif cmd == "bump" then
    bump(args)
end
refuse("refused:openspec-pin:usage", "the first argument must name a command", "use pin | check | drift | install [V] | bump [--to V]")
