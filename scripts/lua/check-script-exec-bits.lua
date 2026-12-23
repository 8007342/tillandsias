#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:731-d89b, order:758-jw6v, order:887-bz88, order:2754-yygq, spec:ci-release
--
-- check-script-exec-bits.lua — refuse a script that callers RUN by path but git
-- tracks (or the worktree holds) as non-executable. PORTED from
-- scripts/check-script-exec-bits.sh and its filter half
-- scripts/lib/exec-bits-filter.awk (2754-yygq); the candidates, the caller
-- corpus, the five patterns, the two exclusions and the grammar are unchanged,
-- and scripts/lua/test-script-exec-bits.lua runs both on the same trees.
--
-- THE DEFECT THIS CLOSES (731-d89b). scripts/resolve-release-run.sh was committed
-- at mode 100644 and the release runbook invoked it by path: on Linux a
-- permission error, not a verdict.
--
-- WHAT IS NOT A DEFECT. `bash scripts/x.sh` works at any mode, and sourced
-- libraries should not be executable at all. The property that breaks is
-- narrower: SOMEONE RUNS THIS PATH WITHOUT NAMING AN INTERPRETER. So callers are
-- read only from places that EXECUTE — scripts/*.sh, build.sh, skill runbooks,
-- litmus yaml and CI workflows — never from prose.
--
-- CANDIDATES (887-bz88): a tracked scripts/ file with a shebang that is
-- non-executable in the INDEX or in the WORKTREE. The worktree view comes from
-- `git diff --raw` (index -> worktree), which reports a mode change exactly when
-- git honours the bit, so a core.filemode=false host (Windows/MSYS) never sees a
-- worktree-only candidate, as the .sh arranged by hand.
--
-- THE PATTERNS are the awk filter's, verbatim, applied to each source LINE (one
-- line at a time, as grep and awk judged it), in the caller-file and line order
-- grep produced, so the FIRST caller named is the same one:
--   bare     (^|[;&|(])[[:space:]]*"?(\./)?PATH([[:space:]"]|$)
--   subst    \$\([[:space:]]*"?(\./)?PATH([[:space:]")]|$)
--   yamlcmd  command:[[:space:]]*"?(ENV=val[[:space:]]+)*(\./)?PATH([[:space:]"]|$)
--   testx    (test[[:space:]]+-x|\[[[:space:]]+-x)[[:space:]]+"?(\./)?PATH([[:space:]"\]]|$)
-- A `test -x` assertion requires the bit and outranks the interpreter exclusion
-- (1321-2ixp); otherwise `bash|sh|source|.` before the path clears the line, and
-- a script matching inside itself is not a caller. PATH is spliced in UNESCAPED,
-- as the awk did, so `.` matches any character there too: parity over purity.
-- A backticked mention is prose and deliberately unprotected (1116-vps5).
--
-- GRAMMAR (exactly one line on stdout)
--   ok:script-exec-bits:<n> checked
--   violation:script-not-executable:<n>
-- Exit 0 when every bare-invoked script is executable.
--
-- Pinned by litmus:script-exec-bit-shape.

local function git(...)
    local r = proc.run{ argv = { "git", ... }, timeout_ms = 120000 }
    return r.code == 0, r.stdout or ""
end
local function lines(s)
    local t = {}
    if s == nil or s == "" then return t end
    if s:sub(-1) ~= "\n" then s = s .. "\n" end
    for l in s:gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end

local _, cf = git("ls-files", "scripts/*.sh", "build.sh", "skills/*/SKILL.md",
    "openspec/litmus-tests/*.yaml", ".github/workflows/*.yml")
local caller_files = {}
for _, f in ipairs(lines(cf)) do if f ~= "" then caller_files[#caller_files + 1] = f end end
if #caller_files == 0 then
    log.raw("  note: no caller files found (not a git checkout?)\n")
    verdict.emit("ok:script-exec-bits:0 checked", 0)
end

-- ── candidates ──────────────────────────────────────────────────────────────
local _, fm = git("config", "--get", "core.filemode")
fm = text.trim(fm)
local filemode_honoured = not (fm == "false" or fm == "False" or fm == "FALSE")

-- index -> worktree mode changes: ":<old> <new> <sha> <sha> <status>\t<path>"
local wt_nonexec = {}
if filemode_honoured then
    local _, raw = git("diff", "--raw", "--", "scripts/")
    for _, l in ipairs(lines(raw)) do
        local new, path = l:match("^:%d+ (%d+) %S+ %S+ %S+\t(.+)$")
        if new and path and new ~= "100755" then wt_nonexec[path] = true end
    end
end

local candidates, index_mode = {}, {}
local _, staged = git("ls-files", "-s", "scripts/")
for _, entry in ipairs(lines(staged)) do
    local mode, path = entry:match("^(%d+) %S+ %d+\t(.+)$")
    if mode and fs.exists(path) then
        index_mode[path] = mode
        local cand = mode == "100644" or (filemode_honoured and wt_nonexec[path])
        if cand then
            local ok, body = pcall(fs.read, path)
            if ok and body and body:sub(1, 2) == "#!" then candidates[#candidates + 1] = path end
        end
    end
end
local checked = #candidates

-- ── one sweep over the caller corpus ────────────────────────────────────────
local dotslash = "(\\./)?"
local envpfx = "([A-Za-z_][A-Za-z_0-9]*=[^[:space:]]*[[:space:]]+)*"
local found, order = {}, {}
if #candidates > 0 then
    local alt = table.concat(candidates, "|")
    -- the grep pre-filter: a superset; each hit is re-judged per candidate below
    local sweep = "((^|[;&|(])[[:space:]]*\"?" .. dotslash .. "(" .. alt .. "))|(\\$\\([[:space:]]*\"?" .. dotslash .. "(" .. alt
        .. "))|(command:[[:space:]]*\"?(" .. envpfx .. ")" .. dotslash .. "(" .. alt .. "))|((test[[:space:]]+-x|\\[[[:space:]]+-x)[[:space:]]+\"?"
        .. dotslash .. "(" .. alt .. "))"
    local pats = {}
    for i, p in ipairs(candidates) do
        pats[i] = {
            bare = "(^|[;&|(])[[:space:]]*\"?" .. dotslash .. p .. "([[:space:]\"]|$)",
            subst = "\\$\\([[:space:]]*\"?" .. dotslash .. p .. "([[:space:]\")]|$)",
            yamlcmd = "command:[[:space:]]*\"?" .. envpfx .. dotslash .. p .. "([[:space:]\"]|$)",
            testx = "(test[[:space:]]+-x|\\[[[:space:]]+-x)[[:space:]]+\"?" .. dotslash .. p .. "([[:space:]\"\\]]|$)",
            interp = "(bash|sh|source|\\.)[[:space:]]+\"?" .. dotslash .. p,
        }
    end
    local pending = #candidates
    for _, f in ipairs(caller_files) do
        if pending == 0 then break end
        local ok, body = pcall(fs.read, f)
        if ok and body then
            for ln, content in ipairs(lines(body)) do
                if text.is_match(content, sweep) then
                    for i, p in ipairs(candidates) do
                        if not found[p] then
                            local P = pats[i]
                            local requires_x = text.is_match(content, P.testx)
                            local hit = requires_x or text.is_match(content, P.bare)
                                or text.is_match(content, P.subst) or text.is_match(content, P.yamlcmd)
                            if hit and (requires_x or not text.is_match(content, P.interp)) and f ~= p then
                                found[p] = f .. ":" .. ln .. ":" .. content
                                pending = pending - 1
                            end
                        end
                    end
                end
            end
        end
    end
end

local violations = 0
for _, p in ipairs(candidates) do
    local hit = found[p]
    if hit then
        violations = violations + 1
        local msg
        if index_mode[p] == "100644" then
            msg = "REFUSED: " .. p .. " is invoked by path but tracked as mode 100644 —\n"
                .. "         on a POSIX host that invocation is a permission error, not a verdict.\n"
                .. "         Fix: git update-index --chmod=+x " .. p .. "\n"
        else
            msg = "REFUSED: " .. p .. " is invoked by path but is NOT EXECUTABLE in the worktree —\n"
                .. "         on a POSIX host that invocation is a permission error, not a verdict.\n"
                .. "         The index still says 100755, so this would become a mode-only\n"
                .. "         regression the moment you stage it (order 887-bz88).\n"
                .. "         Fix: chmod +x " .. p .. "\n"
        end
        log.raw(msg .. "   caller: " .. hit:sub(1, 140) .. "\n")
    end
end

if violations > 0 then
    verdict.emit("violation:script-not-executable:" .. violations, 1)
end
verdict.emit("ok:script-exec-bits:" .. checked .. " checked", 0)
