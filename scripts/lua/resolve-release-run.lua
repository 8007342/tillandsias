#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:601-462g, spec:ci-release
-- @env GH
--
-- resolve-release-run.lua — resolve the release workflow run for a tag, and
-- REFUSE when there is none. Ported from scripts/resolve-release-run.sh: same
-- grammar, same exit codes. Twin of scripts/lua/resolve-open-pr.lua.
--
-- Usage: tillandsias-plan script run scripts/lua/resolve-release-run.lua -- <tag>
--
-- THE DEFECT THIS CLOSES (601-462g's class). merge-to-main-and-release step 7
-- once read `gh run list ... --jq '.[0].databaseId'` and watched the result.
-- When the step-6 dispatch started no run, `gh run list` prints NOTHING and
-- exits 0, and the runbook walked into `gh run watch ""`. Absent and healthy
-- sharing an exit code is the shape 601-462g hunts. Push CI is gone (599-w5jd),
-- so this workflow IS the release; one never watched is one nobody confirmed.
--
-- When the tag resolves locally, the run is matched by its head sha, so an
-- older dispatch on main is never mistaken for this tag's run.
--
-- GRAMMAR (exactly one line on stdout)
--   ok:release-run:<run-id>
--   blocked:release-run:no-tag-given
--   blocked:release-run:no-run-for-tag:<tag>
--   blocked:release-run:gh-failed:<tag>
--
-- Exit 0 on ok, 1 on blocked. $GH overrides the gh binary for fixtures.
--
-- Pinned by scripts/lua/test-resolve-release-run.lua (litmus:release-runbook-external-preconditions-shape).

local tag = arg[1] or ""
if tag == "" then verdict.emit("blocked:release-run:no-tag-given", 1) end
local gh = env.get("GH")
if not gh or gh == "" then gh = "gh" end

local t = proc.run{ argv = { "git", "rev-parse", "--verify", "--quiet", "refs/tags/" .. tag .. "^{commit}" }, timeout_ms = 30000 }
local tag_sha = (t.status == "exited" and t.code == 0) and text.trim(t.stdout or "") or ""
local jq_expr = ".[0].databaseId"
if tag_sha ~= "" then
    jq_expr = '[.[] | select(.headSha == "' .. tag_sha .. '")][0].databaseId'
end

-- `gh` failing and `gh` succeeding with nothing to say are DIFFERENT facts.
local r = proc.run{ argv = { gh, "run", "list", "--workflow=release.yml", "--branch=main",
    "--event=workflow_dispatch", "--limit", "10", "--json", "databaseId,headSha", "--jq", jq_expr },
    timeout_ms = 60000 }
if r.status ~= "exited" or r.code ~= 0 then
    verdict.emit("blocked:release-run:gh-failed:" .. tag, 1)
end

local run_id = (r.stdout or ""):gsub("%s", "")
if run_id == "" or run_id == "null" then
    verdict.emit("blocked:release-run:no-run-for-tag:" .. tag, 1)
end
verdict.emit("ok:release-run:" .. run_id, 0)
