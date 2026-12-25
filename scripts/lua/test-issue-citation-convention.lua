#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:2800-fxsm, order:881-29me
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-issue-citation-convention.lua — behaviour fixture for
-- scripts/lua/check-issue-citation-convention.lua (881-29me; Lua since 2800-fxsm).
-- Each scenario runs in a scratch git repo and asserts the verdict and exit code.
-- It was the stage-1 PARITY fixture: the same scenarios against the .sh and the
-- Lua, green on linux and msys (doris, deee64b45). Stage 2 retired the .sh.
--
--
-- Verdict: ok:issue-citation-convention:<n> arms | violation:issue-citation-convention:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("issue-citation-convention")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:refuse("no-plan-binary: set TILLANDSIAS_PLAN_BIN or build target/release/tillandsias-plan") end
local d = T:scratch()
local R, RA = d.rel .. "/repo", d.abs .. "/repo"
fs.mkdir(R .. "/scripts"); fs.mkdir(R .. "/plan/issues")
local function git(...) local a = { "git", "-C", RA }; for _, v in ipairs({ ... }) do a[#a + 1] = v end; return T:must(a) end
git("init", "-q", "-b", "main")
git("config", "user.email", "fixture@example.invalid"); git("config", "user.name", "fixture")
fs.write(R .. "/plan/issues/old.md", "# old\nan old citation main.rs:1136 stays: existing lines are not judged\n")
git("add", "-A"); git("commit", "-q", "-m", "base"); git("tag", "base")

local function run(argv, extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), TMPDIR = env.get("TMPDIR") or "/tmp",
                TILLANDSIAS_ISSUE_CITATION_BASE = "base" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = proc.run{ argv = argv, cwd = RA, env = e, timeout_ms = 120000 }
    return (r.stdout or ""):gsub("\n+$", ""), r.code, r.stderr or ""
end
local function both(name, want, rc, extra)
    local lo, lc, le = run({ PLAN, "script", "run", ROOT .. "/scripts/lua/check-issue-citation-convention.lua" }, extra)
    T:arm(name, lo == want and lc == rc,
        ("got=%q rc=%s | want=%q rc=%s\n  stderr=%q"):format(lo, lc, want, rc, le))
end
local function reset() T:must{ "git", "-C", RA, "checkout", "-q", "-f", "main" }; T:must{ "git", "-C", RA, "reset", "-q", "--hard", "base" }; T:must{ "git", "-C", RA, "clean", "-qfd", "plan" } end

both("1 nothing added is ok, and an existing citation is not judged", "ok:issue-citation-convention:0 checked", 0)
fs.write(R .. "/plan/issues/old.md", "# old\nan old citation main.rs:1136 stays: existing lines are not judged\ncite by symbol: `main.rs` `build_git_run_args`\n")
both("2 an added symbol citation is ok", "ok:issue-citation-convention:0 checked", 0)
fs.write(R .. "/plan/issues/old.md", "# old\nan old citation main.rs:1136 stays: existing lines are not judged\nsee crates/x/src/main.rs:42 and lib.sh:7\n")
both("3 an added tracked line citation is refused, one line, two hits on stderr", "violation:issue-citation-line-numbers:1", 1)
reset()
fs.write(R .. "/plan/issues/new.md", "# new\nsee a.toml:3\nquoting a drifted one: main.rs:9 <!-- cite-ok: evidence of drift -->\nand x.go:1\n")
both("4 an untracked document is read; cite-ok exempts its line", "violation:issue-citation-line-numbers:2", 1)
reset()
fs.write(R .. "/plan/issues/new.md", "# new\nprose-to-prose is allowed: other.md:12\nno dot before: .rs:4  wrong ext: a.rsx:5  under: a.c_rs:6\n")
both("5 non-code extensions and near-misses are not citations", "ok:issue-citation-convention:0 checked", 0)
reset()
fs.write(R .. "/plan/issues/new.md", "a slash before the dot counts: dir/.sh:3\n")
both("6 any character before the dot counts, as the ERE's + requires", "violation:issue-citation-line-numbers:1", 1)
reset()
both("7 an unavailable base is a noted zero, not a failure", "ok:issue-citation-convention:0 checked", 0, { TILLANDSIAS_ISSUE_CITATION_BASE = "no-such-ref" })
both("8 an absent issue dir is a zero", "ok:issue-citation-convention:0 checked", 0, { TILLANDSIAS_ISSUE_CITATION_DIR = "plan/nowhere" })
both("9 a named but unavailable HEAD fails closed", "violation:issue-citation-head-unavailable:1", 1, { TILLANDSIAS_ISSUE_CITATION_HEAD = "no-such-ref" })
T:must{ "git", "-C", RA, "checkout", "-q", "-b", "pushed" }
fs.write(R .. "/plan/issues/pushed.md", "pushed: main.rs:10\n")
git("add", "-A"); git("commit", "-q", "-m", "pushed")
fs.write(R .. "/plan/issues/worktree-only.md", "untracked: lib.rs:1\n")
both("10 with a HEAD ref the push is judged and untracked files are not", "violation:issue-citation-line-numbers:1", 1, { TILLANDSIAS_ISSUE_CITATION_HEAD = "pushed" })
both("11 a HEAD ref with a single-file pathspec scopes the verdict", "ok:issue-citation-convention:0 checked", 0,
    { TILLANDSIAS_ISSUE_CITATION_HEAD = "pushed", TILLANDSIAS_ISSUE_CITATION_DIR = "plan/issues/old.md" })
T:must{ "git", "-C", RA, "checkout", "-q", "-f", "main" }
reset()
fs.write(R .. "/plan/issues/locked.md", "no citations here\n")
T:must{ "chmod", "000", RA .. "/plan/issues/locked.md" }
if T:run{ "cat", RA .. "/plan/issues/locked.md" }.code ~= 0 then
    both("12 an untracked document it cannot read is refused, not counted clean (doris, msys)", "violation:issue-citation-unreadable:1", 1)
else out.line("skip: 12 chmod 000 leaves the file readable here (root, or Windows)") end
T:must{ "chmod", "644", RA .. "/plan/issues/locked.md" }
T:finish()
