#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, plan 1325-ygq5, order:2632-fmvu
-- @env TILLANDSIAS_ADDED_TEST_BASE TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_ADDED_TEST_REFERENCE_ENFORCE
--
-- check-added-test-is-referenced.lua — name, at push time, a test this push ADDS
-- that nothing which runs on its own can fail because of. PORTED from
-- scripts/check-added-test-is-referenced.sh (2632-fmvu); the rule, the diff
-- scope, the manifest and the grandfather lists are unchanged.
--
-- THE RULE IS ONE SENTENCE AND IT IS ORGAN-INDEPENDENT:
--   A TEST IS NOT DONE UNTIL SOMETHING THAT RUNS ON ITS OWN CAN FAIL BECAUSE OF IT.
--
-- Both organs' artifacts run green by hand, which is how an author checks; only
-- the suite or the gate that never ran them knows, and it reports the absence as
-- a SMALLER TOTAL. Specimens (pirria, 2026-09-20/21): a litmus yaml never added
-- to openspec/litmus-bindings.yaml, and scripts/test-reset-flags-are-accepted.sh
-- committed with no step, no build.sh line and no binding. Filed against the
-- SHAPE, so it fires for either organ.
--
-- DIFF-SCOPED: only tests this push ADDS (A, staged, untracked) — never an edit
-- to an inherited one, so the standing count stays countable, not radioactive.
--
-- MIGRATION PHASE: an unreferenced add is ADVISORY (exit 0) and carries the
-- standing count, so the flip to refusal is made against a number.
-- TILLANDSIAS_ADDED_TEST_REFERENCE_ENFORCE=1 refuses. The .sh printed `warn:`;
-- `warn:` is not a door verdict word on any runner (v56.11.30.1 stable
-- included), so the port says `advisory:`, a legacy word every runner since
-- 2193-vtbl carries with exit 0.
--
-- RUNNER SURFACE (coordinator condition on 2632-fmvu): only fs.read, fs.list,
-- fs.exists, proc.run, env.get, text.trim, log.raw and verdict.emit — every one
-- present in v56.11.30.1 stable — so a host whose resolved plan binary is the
-- stable one runs this unchanged.
--
-- The repo is the caller's checkout (cwd, or TILLANDSIAS_REPO_ROOT): fs.* and
-- git both judge it.
--
-- Grammar (one line on stdout):
--   ok:added-test-referenced:<n> checked standing=<n> surfaces=<n>          exit 0
--   advisory:added-test-unreferenced:<n> standing=<n> surfaces=<n>         exit 0
--   violation:added-test-unreferenced:<n>                                  exit 1 (enforce) / 2 (no manifest)
--   refused:added-test-referenced:git-could-not-run                       exit 1 (2768-ys8s)
--
-- Pinned by litmus:added-test-is-referenced-shape.

local MANIFEST = "scripts/test-reference-surfaces.manifest"
local SHELL_GRANDFATHERED = "scripts/unreferenced-grandfathered.txt"
local LITMUS_GRANDFATHERED = "openspec/litmus-tests/unbound-grandfathered.txt"

local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local base_ref = envs("TILLANDSIAS_ADDED_TEST_BASE") or envs("TILLANDSIAS_GATE_DIFF_BASE") or "origin/linux-next"
local enforce = env.get("TILLANDSIAS_ADDED_TEST_REFERENCE_ENFORCE") == "1"

local function lines(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local function read(p) local ok, b = pcall(fs.read, p); if ok then return b end; return nil end

if not fs.exists(MANIFEST) then
    -- The surface is the whole meaning of "referenced": without it a green would
    -- be a lie rather than a skip.
    log.raw("REFUSED: " .. MANIFEST .. " is missing — 'referenced' has no definition, so this guard cannot answer.\n")
    verdict.emit("violation:added-test-unreferenced:0", 2)
end

-- A glob in the LAST path component only (every manifest pattern is that shape).
local function glob(pattern)
    if not pattern:find("[%*%?%[]") then
        return fs.exists(pattern) and { pattern } or {}
    end
    local dir, base = pattern:match("^(.*)/([^/]*)$")
    if not dir then dir, base = ".", pattern end
    if dir:find("[%*%?%[]") then return {} end
    local lua_pat = "^" .. base:gsub("[%^%$%(%)%%%.%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".") .. "$"
    local names = fs.list(dir)
    local outl = {}
    for _, n in ipairs(names or {}) do
        if n:match(lua_pat) then outl[#outl + 1] = (dir == "." and n or dir .. "/" .. n) end
    end
    return outl
end

-- --- expand the declared surface into ONE haystack per organ ---------------
local hay = { shell = {}, litmus = {} }
local surfaces, missing = 0, {}
for _, l in ipairs(lines(read(MANIFEST))) do
    local organ, pattern = l:match("^%s*(%S+)%s+(%S+)")
    if organ and organ:sub(1, 1) ~= "#" then
        surfaces = surfaces + 1
        local m = glob(pattern)
        if #m == 0 then missing[#missing + 1] = organ .. " " .. pattern end
        for _, p in ipairs(m) do
            local b = read(p)
            if b and hay[organ] then hay[organ][#hay[organ] + 1] = b end
        end
    end
end
if #missing > 0 then
    log.raw("NOTE: declared surface patterns that matched no file (the surface may have moved):\n")
    for i = 1, math.min(5, #missing) do log.raw("   " .. missing[i] .. "\n") end
end
-- NUL between files: a needle never spans two of them.
local HAY = { shell = table.concat(hay.shell, "\0"), litmus = table.concat(hay.litmus, "\0") }
local function referenced(needle, organ)
    return HAY[organ] ~= "" and HAY[organ]:find(needle, 1, true) ~= nil
end

-- --- the standing count ------------------------------------------------------
local standing = 0
for _, n in ipairs(fs.list("scripts") or {}) do
    if n:match("^test%-.*%.sh$") and not referenced(n, "shell") then standing = standing + 1 end
end

-- 2768-ys8s (common.proc pilot): git's outcome is typed. "failed" is git's
-- answer (rev-parse: the ref does not exist; diff: no such ref), and keeps
-- today's meaning. "could-not-run" (git missing, timed out, killed, clipped)
-- is NO answer, and refuses: before this, `r.code == 0` read a git that never
-- started as "base ref unavailable" and the guard printed ok.
local cp = require "common.proc"
local function git(...)
    local r = cp.run{ argv = { "git", ... }, timeout_ms = 120000 }
    if r.outcome == "could-not-run" then
        log.raw("REFUSED: git " .. table.concat({ ... }, " ") .. " could not run: " .. r.why .. "\n")
        verdict.emit("refused:added-test-referenced:git-could-not-run", 1)
    end
    return r.outcome == "ran", r.stdout or ""
end
if not git("rev-parse", "--verify", "--quiet", base_ref .. "^{commit}") then
    log.raw("  note: base ref '" .. base_ref .. "' unavailable — added-test enforcement skipped\n")
    verdict.emit("ok:added-test-referenced:0 checked standing=" .. standing .. " surfaces=" .. surfaces, 0)
end

-- --- candidates: what THIS push adds ----------------------------------------
local SPECS = { "scripts/test-*.sh", "openspec/litmus-tests/*.yaml" }
local seen, candidates = {}, {}
local function collect(...)
    local ok, o = git(...)
    if not ok then return end
    for _, f in ipairs(lines(o)) do
        if f ~= "" and not seen[f] then seen[f] = true; candidates[#candidates + 1] = f end
    end
end
collect("diff", "--name-only", "--diff-filter=A", base_ref, "--", SPECS[1], SPECS[2])
collect("diff", "--name-only", "--cached", "--diff-filter=A", "--", SPECS[1], SPECS[2])
collect("ls-files", "--others", "--exclude-standard", "--", SPECS[1], SPECS[2])
table.sort(candidates)

local function grandfathered(name, list)
    for _, l in ipairs(lines(read(list))) do
        if not l:match("^%s*#") then
            local v = l:gsub("%s*#.*$", ""):gsub("%s*$", "")
            if v == name then return true end
        end
    end
    return false
end

local checked, unreferenced = 0, 0
for _, f in ipairs(candidates) do
    local body = read(f)
    if body then
        local needle, organ, grand, fix
        if f:match("^scripts/test%-[^/]*%.sh$") then
            needle = f:match("([^/]+)$"); organ = "shell"; grand = SHELL_GRANDFATHERED
            fix = "add a scripts/gate-steps.d/*.step that runs it, a build.sh/local-ci.sh call, or a litmus yaml that invokes it"
        elseif f:match("^openspec/litmus%-tests/[^/]*%.yaml$") then
            local retired = false
            for _, l in ipairs(lines(body)) do
                if not needle and l:match("^name:") then needle = (l:gsub("^name: *", ""):gsub(" ", "")) end
                if l:match("^phase: *retired *$") then retired = true end
            end
            if needle == "" then needle = nil end
            if needle and not retired then
                organ = "litmus"; grand = LITMUS_GRANDFATHERED
                fix = "add '" .. needle .. "' to its spec's litmus_tests: list in openspec/litmus-bindings.yaml"
            else
                needle = nil
            end
        end
        if needle then
            checked = checked + 1
            if not referenced(needle, organ) then
                if grandfathered(needle, grand) then
                    log.raw("  declared unreferenced (grandfathered): " .. needle .. "\n")
                else
                    unreferenced = unreferenced + 1
                    log.raw("UNREFERENCED TEST ADDED: " .. f .. "\n"
                        .. "   nothing in the declared reference surface (" .. organ .. ") names '" .. needle .. "', so this test\n"
                        .. "   CANNOT FAIL A GATE. Run by hand it will pass, and that pass means nothing.\n"
                        .. "   To make it real: " .. fix .. "\n"
                        .. "   To declare it deliberately unreferenced: add '" .. needle .. "' to " .. grand .. " with a reason.\n")
                end
            end
        end
    end
end

if unreferenced > 0 then
    if enforce then verdict.emit("violation:added-test-unreferenced:" .. unreferenced, 1) end
    log.raw("  ADVISORY (migration phase): standing unreferenced shell tests = " .. standing .. ". The flip to\n"
        .. "  refusal is a decision made against that number — set\n"
        .. "  TILLANDSIAS_ADDED_TEST_REFERENCE_ENFORCE=1 to refuse now.\n")
    verdict.emit("advisory:added-test-unreferenced:" .. unreferenced .. " standing=" .. standing .. " surfaces=" .. surfaces, 0)
end
verdict.emit("ok:added-test-referenced:" .. checked .. " checked standing=" .. standing .. " surfaces=" .. surfaces, 0)
