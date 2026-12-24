#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:881-29me, order:889-twhe, order:2800-fxsm
-- @env TILLANDSIAS_ISSUE_CITATION_DIR TILLANDSIAS_ISSUE_CITATION_BASE TILLANDSIAS_ISSUE_CITATION_HEAD TILLANDSIAS_GATE_DIFF_BASE
--
-- check-issue-citation-convention.lua — refuse NEWLY ADDED `file.rs:123` line
-- citations in plan/issues/. PORTED from check-issue-citation-convention.sh
-- (2800-fxsm), which is retired: the gate (build.sh), the pre-push hook's
-- plan-only lane and relay-preflight run this. Its cases are in
-- scripts/lua/test-issue-citation-convention.lua (the stage-1 parity fixture).
-- An issues-only push therefore needs a plan binary (coordinator ruling (a)).
--
-- WHY (order 881-29me, measured on yoga 2026-08-25): six of six `file:line`
-- citations in one audit pointed at unrelated code, all IN RANGE, so a "file
-- has that many lines" check would have passed every one. Cite CODE by SYMBOL.
-- Diff-scoped: only ADDED lines are judged, so existing citations burn down as
-- documents are revised. Opt-out: end the line with `<!-- cite-ok: <reason> -->`.
--
-- The repo is the CALLER's checkout (git in its PWD), as the .sh's was the
-- checkout its copy sat in.
--
--   ok:issue-citation-convention:<n> checked          exit 0
--   violation:issue-citation-line-numbers:<n>         exit 1
--   violation:issue-citation-head-unavailable:1       exit 1

local function run(argv, ms) return proc.run({ argv = argv, timeout_ms = ms or 120000 }) end
local function okr(r) return r.status == "exited" and r.code == 0 end
local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

local top = run({ "git", "rev-parse", "--show-toplevel" }, 30000)
local ROOT = text.trim(top.stdout or "")
if not okr(top) or ROOT == "" then verdict.emit("ok:issue-citation-convention:0 checked", 0) end
local function git(...) local a = { "git", "-C", ROOT }; for _, v in ipairs({ ... }) do a[#a + 1] = v end; return run(a) end

local ISSUE_DIR = envs("TILLANDSIAS_ISSUE_CITATION_DIR") or "plan/issues"
local base = envs("TILLANDSIAS_ISSUE_CITATION_BASE") or envs("TILLANDSIAS_GATE_DIFF_BASE") or "origin/linux-next"
local head = envs("TILLANDSIAS_ISSUE_CITATION_HEAD")

-- 889-twhe: with a HEAD ref the REF decides what exists, and ISSUE_DIR may be a
-- single-file pathspec; only without one does an absent directory read as zero.
if not head then
    local p = ISSUE_DIR:sub(1, 1) == "/" and ISSUE_DIR or (ROOT .. "/" .. ISSUE_DIR)
    if not okr(run({ "test", "-e", p }, 10000)) then verdict.emit("ok:issue-citation-convention:0 checked", 0) end
end
if not okr(git("rev-parse", "--verify", "--quiet", base .. "^{commit}")) then
    -- an unavailable base is an UNKNOWN on a fresh clone: say so, do not fail
    verdict.emit("ok:issue-citation-convention:0 checked", 0,
        "  note: base ref '" .. base .. "' unavailable — added-citation enforcement skipped")
end
if head and not okr(git("rev-parse", "--verify", "--quiet", head .. "^{commit}")) then
    -- fail CLOSED: a caller that NAMED a head believes it is validating something
    verdict.emit("violation:issue-citation-head-unavailable:1", 1,
        "  error: head ref '" .. head .. "' unavailable — refusing to report a pass")
end

-- Added lines (`+`, not the `+++` header), plus wholly-untracked documents when no
-- head is named (a ref has no untracked files). Untracked files are CONCATENATED
-- as the .sh's `cat` did, so a file without a final newline joins the next one.
--
-- ONE FILE AT A TIME. proc.run caps a capture at 8 MiB and marks it `truncated`;
-- a whole-directory diff against an old base passed that (9.6 MB at
-- origin/linux-next~200, measured 2026-12-11) and the first draft judged only the
-- first 8 MiB, printing a well-formed, smaller count. Per file, a capture still
-- truncated is a REFUSAL: a partial read must never read as a complete one.
local function refuse_truncated(what)
    verdict.emit("violation:issue-citation-diff-unreadable:1", 1,
        "  error: the diff of " .. what .. " exceeds the runner's capture cap — refusing to report a count from a partial read")
end
-- diff <opt> <base> [<head>] -- <path>: the head ref sits right after the base
local function range(...) local a = { ... }; if head then table.insert(a, 4, head) end; return a end
local names = git(table.unpack(range("diff", "--name-only", base, "--", ISSUE_DIR)))
if names.truncated then refuse_truncated(ISSUE_DIR .. " (names)") end
local body = {}
for f in ((names.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
    if f ~= "" then
        local d = git(table.unpack(range("diff", "--unified=0", base, "--", ":(literal)" .. f)))
        if d.truncated then refuse_truncated(f) end
        for l in ((d.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
            if l:sub(1, 1) == "+" and l:sub(1, 3) ~= "+++" then body[#body + 1] = l:sub(2) .. "\n" end
        end
    end
end
if not head then
    local u = git("ls-files", "--others", "--exclude-standard", "--", ISSUE_DIR)
    for f in ((u.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        -- cat, not fs.read: fs is confined to the RUNNER's repo, and the caller's
        -- checkout (a fixture scaffold, a worktree) need not be that one
        if f ~= "" then
            local c = run({ "cat", ROOT .. "/" .. f }, 30000)
            if c.truncated then refuse_truncated(f) end
            -- doris (msys, 2800-fxsm): a failed read used to be SKIPPED, so the file counted as
            -- clean. A document this check cannot read is one it cannot vouch for: refuse.
            if not okr(c) then
                verdict.emit("violation:issue-citation-unreadable:1", 1,
                    "  error: could not read untracked " .. f .. " (" .. tostring(c.status) .. " rc=" .. tostring(c.code) .. ") — refusing to report it clean")
            end
            body[#body + 1] = c.stdout or ""
        end
    end
end

local EXT = { rs = true, sh = true, toml = true, conf = true, py = true, js = true, ts = true, c = true, h = true, cpp = true, go = true }
local violations, checked, err = 0, 0, {}
for line in (table.concat(body)):gmatch("([^\n]*)\n?") do
    if not line:find("<!-- cite-ok:", 1, true) then
        local hits = {}
        -- [A-Za-z0-9_./-]+\.(ext):[0-9]+ — a maximal run of path characters is
        -- exactly where any match of that ERE must sit, so test its suffix
        for name, n in line:gmatch("([%w_%./%-]+):(%d+)") do
            local ext = name:match(".%.(%w+)$")   -- the ERE's `+` needs one character before the dot
            if ext and EXT[ext] then hits[#hits + 1] = name .. ":" .. n end
        end
        if #hits > 0 then
            checked, violations = checked + 1, violations + 1
            for _, h in ipairs(hits) do err[#err + 1] = "  new line-number citation: " .. h end
        end
    end
end

if violations > 0 then
    err[#err + 1] = "  Cite CODE by SYMBOL, not by line: `main.rs` `build_git_run_args`."
    err[#err + 1] = "  A symbol survives every edit that does not rename it; a line number does not."
    err[#err + 1] = "  Measured: 6 of 6 citations in one audit pointed at unrelated code (order 881-29me)."
    err[#err + 1] = "  If the line number IS the point (quoting a drifted citation as evidence),"
    err[#err + 1] = "  end the line with: <!-- cite-ok: why this needs a line number -->"
    verdict.emit("violation:issue-citation-line-numbers:" .. violations, 1, table.concat(err, "\n"))
end
verdict.emit("ok:issue-citation-convention:" .. checked .. " checked", 0)
