#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:cheatsheet-tooling, spec:default-image
-- @trace order:448
--
-- check-cheatsheet-image-copy.lua — the committed forge-image copy
-- images/default/cheatsheets/ must equal the authored tree cheatsheets/,
-- file for file and byte for byte. READ-ONLY: it compares, it never stages.
--
--   tillandsias-plan script run scripts/lua/check-cheatsheet-image-copy.lua [-- --selftest]
--
-- WHY (order 448). The image copy is TRACKED on purpose (decision
-- 2026-08-16, plan/issues/cheatsheet-derived-tree-tracking-decision-2026-08-16.md):
-- build.rs embeds images/ and the end-user lane builds the forge image from
-- that snapshot, so a stale copy ships stale cheatsheets to every
-- curl-installed user. The pre-commit re-sync (a9c728740) closes the drift on
-- hosts that installed hooks; nothing closed it for a host that did not, and
-- ./build.sh --check ran no comparison, so such drift reached trunk
-- unchallenged.
--
-- WHY READ-ONLY. The earlier objection to a gate step was that
-- stage-image-cheatsheets.sh --verify REGENERATES the tree, dirtying the
-- worktree mid-gate. Comparing needs no regeneration: on a fresh clone both
-- trees are committed and equal, so the check passes without writing. A
-- violation names the remedy the stager already prints; it does not apply it.
--
-- Output grammar (exactly one line on stdout):
--   ^(ok:cheatsheet-image-copy:[0-9]+ files|violation:cheatsheet-image-copy:[0-9]+ differ|blocked:cheatsheet-image-copy:no-tree:.+)$
-- Differences and the why/remedy go to stderr.

local SRC, DST = "cheatsheets", "images/default/cheatsheets"

-- relpath -> bytes for every regular file under dir.
local function tree(dir)
    local okw, files = pcall(fs.walk, dir)
    if not okw or not files then return nil end
    local t = {}
    for _, f in ipairs(files) do
        if f:sub(1, #dir + 1) == dir .. "/" then
            t[f:sub(#dir + 2)] = fs.read(f) or ""
        end
    end
    return t
end

-- Names of entries that differ: missing on either side, or different bytes.
local function compare(a, b)
    local diff = {}
    for k, v in pairs(a) do
        if b[k] == nil then diff[#diff + 1] = "missing-in-image:" .. k
        elseif b[k] ~= v then diff[#diff + 1] = "differs:" .. k end
    end
    for k in pairs(b) do
        if a[k] == nil then diff[#diff + 1] = "extra-in-image:" .. k end
    end
    table.sort(diff)
    return diff
end

if arg and arg[1] == "--selftest" then
    local cases = {
        { { a = "1" }, { a = "1" }, 0 },
        { { a = "1" }, { a = "2" }, 1 },          -- stale bytes
        { { a = "1", b = "2" }, { a = "1" }, 1 }, -- new sheet never copied
        { { a = "1" }, { a = "1", c = "3" }, 1 }, -- sheet deleted, copy kept
    }
    local fail = 0
    for i, c in ipairs(cases) do
        local n = #compare(c[1], c[2])
        if n ~= c[3] then fail = fail + 1; log.raw("selftest case " .. i .. ": want " .. c[3] .. " got " .. n) end
    end
    if fail ~= 0 then verdict.emit("violation:cheatsheet-image-copy-selftest:" .. fail .. " failed", 1) end
    verdict.emit("ok:cheatsheet-image-copy-selftest:" .. #cases .. " cases", 0)
end

local src, dst = tree(SRC), tree(DST)
if not src or table.is_empty(src) then verdict.emit("blocked:cheatsheet-image-copy:no-tree:" .. SRC, 2) end
if not dst then verdict.emit("blocked:cheatsheet-image-copy:no-tree:" .. DST, 2) end

local diff = compare(src, dst)
if #diff > 0 then
    for _, d in ipairs(diff) do log.raw("  " .. d) end
    log.raw("  why: " .. DST .. " is the tracked build input the forge image is built from (order 448)")
    log.raw("  remedy: scripts/stage-image-cheatsheets.sh --stage && git add -f " .. DST)
    verdict.emit("violation:cheatsheet-image-copy:" .. #diff .. " differ", 1)
end
local n = 0
for _ in pairs(src) do n = n + 1 end
verdict.emit("ok:cheatsheet-image-copy:" .. n .. " files", 0)
