#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:601-462g, spec:ci-release
-- @env GH
--
-- resolve-open-pr.lua — resolve the open <head> -> <base> PR number, and REFUSE
-- when there is none. Ported from scripts/resolve-open-pr.sh: same grammar, same
-- exit codes.
--
-- Usage: tillandsias-plan script run scripts/lua/resolve-open-pr.lua -- [base=main] [head=linux-next]
--
-- THE DEFECT THIS CLOSES. merge-to-main-and-release step 2 once read
-- `gh pr list ... --json number --jq '.[0].number'` and tested it for emptiness.
-- On an EMPTY array that prints the literal `null`, not an empty string, so with
-- no open PR `gh pr create` never ran and the runbook announced `PR #null` and
-- walked into step 3 to merge a pull request that does not exist.
-- scripts/resolve-release-run.sh is its sibling; the pair reads as one pattern.
--
-- GRAMMAR (exactly one line on stdout)
--   ok:open-pr:<number>
--   blocked:open-pr:none-open:<head>-><base>
--   blocked:open-pr:gh-failed:<head>-><base>
--
-- Exit 0 on ok, 1 on blocked. $GH overrides the gh binary for fixtures.
--
-- Pinned by scripts/lua/test-resolve-open-pr.lua (litmus:release-runbook-external-preconditions-shape).

local base = (arg[1] and arg[1] ~= "") and arg[1] or "main"
local head = (arg[2] and arg[2] ~= "") and arg[2] or "linux-next"
local gh = env.get("GH")
if not gh or gh == "" then gh = "gh" end

-- `gh` failing (network, auth, no repo) and `gh` succeeding with nothing to say
-- are DIFFERENT facts: the first means retry, the second means create a PR.
local r = proc.run{ argv = { gh, "pr", "list", "--base", base, "--head", head, "--state", "open",
    "--json", "number", "--jq", ".[0].number" }, timeout_ms = 60000 }
if r.status ~= "exited" or r.code ~= 0 then
    verdict.emit("blocked:open-pr:gh-failed:" .. head .. "->" .. base, 1)
end

local number = (r.stdout or ""):gsub("%s", "")
if number == "" or number == "null" then
    verdict.emit("blocked:open-pr:none-open:" .. head .. "->" .. base, 1)
end
verdict.emit("ok:open-pr:" .. number, 0)
