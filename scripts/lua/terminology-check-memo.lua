#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1054-zvq4, order:2624-8gcd
-- @env TILLANDSIAS_TERMINOLOGY_DICT TILLANDSIAS_LOCALE_DIR TILLANDSIAS_TERMINOLOGY_MEMO PATH
--
-- terminology-check-memo.lua — memoise the user-visible terminology check
-- (scripts/lua/check-terminology.lua) on exactly the inputs its verdict depends on.
-- Port of scripts/terminology-check-memo.sh (shell-to-lua debt, 2624-8gcd).
--
-- THIS IS A MEMO, NOT A SKIP: a miss RUNS the check; a hit repeats a verdict
-- the same bytes earned. The key names its inputs (dictionary, every scanned
-- locale file by NAME and content, and the checker itself), so a file
-- appearing, a changed byte, or a changed checker are all misses. The checker
-- honours TILLANDSIAS_TERMINOLOGY_DICT and TILLANDSIAS_LOCALE_DIR, so the key
-- resolves the same two paths from the same variables. Measured cost of the
-- check this saves (1001-q3zf audit): 14-33 s per gate across three hosts.
--
-- Usage: tillandsias-plan script run scripts/lua/terminology-check-memo.lua -- <verb>
--   digest -> prints the sha256 key                                           (exit 0)
--   check  -> ok:terminology-check-memoized:<d8>                              (exit 0)
--             skip:terminology-check-memo:miss:no-memo                        (exit 1)
--             skip:terminology-check-memo:miss:dictionary-locales-or-instrument-changed (exit 1)
--   record -> ok:terminology-check-memo-recorded:<d8>  (writes the key)       (exit 0)
-- A miss was `miss:<reason>` in the .sh. `miss:` is not a door verdict word,
-- so it is carried after `skip:terminology-check-memo:`. The gate reads only
-- the exit code (build.sh: `if … check; then` hit, else run the checker).
--
-- Files are read with `cat`, not fs.read: the dictionary and locale dir may be
-- overridden to paths outside this checkout, and the memo lives in the git dir,
-- which for a worktree is outside it too.

local INSTRUMENT = "scripts/lua/check-terminology.lua"

local function git1(...)
    local a = { "git", ... }
    local r = proc.run{ argv = a, timeout_ms = 30000 }
    return r.code == 0 and text.trim(r.stdout or "") or nil
end
local ROOT = git1("rev-parse", "--show-toplevel")
if not ROOT or ROOT == "" then verdict.emit("skip:terminology-check-memo:miss:not-a-git-repo", 1) end
local GIT_DIR = git1("rev-parse", "--absolute-git-dir")
if not GIT_DIR or GIT_DIR == "" then verdict.emit("skip:terminology-check-memo:miss:no-git-dir", 1) end

local function envor(k, d) local v = env.get(k); if v == nil or v == "" then return d end; return v end
local MEMO = envor("TILLANDSIAS_TERMINOLOGY_MEMO", GIT_DIR .. "/tillandsias-terminology-check.memo")
local DICT = envor("TILLANDSIAS_TERMINOLOGY_DICT", ROOT .. "/locales/terminology.toml")
local LOCALE_DIR = envor("TILLANDSIAS_LOCALE_DIR", ROOT .. "/locales")

local function read(path)
    local r = proc.run{ argv = { "cat", path }, timeout_ms = 30000 }
    if r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function is_file(p) return proc.run{ argv = { "test", "-f", p }, timeout_ms = 10000 }.code == 0 end

local function digest()
    local lines = {}
    local function add(tag, path)
        local body = read(path)
        if body then lines[#lines + 1] = tag .. ":" .. path .. " " .. hash.sha256(body) end
    end
    if is_file(DICT) then add("dict", DICT) end
    -- Every *.toml directly in the locale dir except the dictionary, by name.
    local ls = proc.run{ argv = { "find", LOCALE_DIR, "-mindepth", "1", "-maxdepth", "1", "-type", "f", "-name", "*.toml" }, timeout_ms = 30000 }
    for p in (ls.stdout or ""):gmatch("[^\n]+") do
        if not p:match("/terminology%.toml$") then add("scan", p) end
    end
    if is_file(ROOT .. "/" .. INSTRUMENT) then add("tool", ROOT .. "/" .. INSTRUMENT) end
    table.sort(lines)  -- stable across hosts: the key does not depend on listing order
    return hash.sha256(table.concat(lines, "\n") .. "\n")
end

local verb = arg[1] or ""
if verb == "digest" then
    out.line(digest())
    verdict.emit("ok:terminology-check-memo:digest", 0)
elseif verb == "check" then
    local d = digest()
    local memo = read(MEMO)
    if memo and text.trim(memo) == d then
        verdict.emit("ok:terminology-check-memoized:" .. d:sub(1, 8), 0)
    end
    verdict.emit("skip:terminology-check-memo:miss:" .. (memo and "dictionary-locales-or-instrument-changed" or "no-memo"), 1)
elseif verb == "record" then
    local d = digest()
    local w = proc.run{ argv = { "tee", MEMO }, stdin = d .. "\n", timeout_ms = 10000 }
    if w.code ~= 0 then verdict.emit("refused:terminology-check-memo:record-failed:" .. MEMO, 1) end
    verdict.emit("ok:terminology-check-memo-recorded:" .. d:sub(1, 8), 0)
else
    verdict.emit("refused:terminology-check-memo:usage:digest|check|record", 2)
end
