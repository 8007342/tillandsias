-- @trace order:2683-3q5h, spec:expert-serve-grounded-pipeline
-- @class observing
--
-- plan-image-bin.lua — THE one rule for "may this checkout use the image's tillandsias-plan?",
-- run by `<image tillandsias-plan> script run --helper`. Called by images/default/lib-common.sh
-- (forge_experts_use_image_binary, before the expert build) and scripts/spec-index-ensure.sh
-- (before resolve_plan_binary), so neither derives it.
--
-- Arguments: <commit-file> <checkout>
--   commit-file  the image's record of the commit its binary was built from
--                (/usr/local/lib/tillandsias/policy-bin/source-commit)
-- Output, one line:
--   image <commit>   the checkout's crate is not newer: use the image binary
--   newer <reason>   build from source; reason is one of no-record, no-git, dirty,
--                    no-crate-history, not-ancestor
-- Newer means: `git log -1 --format=%H -- crates/tillandsias-plan` is not an ancestor of the
-- recorded commit, or the crate has uncommitted changes. Anything unknowable counts as newer.
-- It never errors.

local commit_file, checkout = arg[1] or "", arg[2] or "."
local CRATE = "crates/tillandsias-plan"

local function run(argv)
    local r = proc.run{ argv = argv, stdin = "", timeout_ms = 10000 }
    return r.status == "exited" and r.code or -1, r.stdout or ""
end
local function git(...) return run({ "git", "-C", checkout, ... }) end

local function decide()
    local _, rec = run({ "cat", commit_file })
    local commit = rec:match("^%s*(%x+)%s*$")
    if not commit then return "newer no-record" end
    local code, dirty = git("status", "--porcelain", "--", CRATE)
    if code ~= 0 then return "newer no-git" end
    if dirty:match("%S") then return "newer dirty" end
    local c2, head = git("log", "-1", "--format=%H", "--", CRATE)
    head = head:match("^(%x+)")
    if c2 ~= 0 or not head then return "newer no-crate-history" end
    if git("merge-base", "--is-ancestor", head, commit) == 0 then return "image " .. commit end
    return "newer not-ancestor"
end

out.line(decide())
