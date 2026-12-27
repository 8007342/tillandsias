#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_ARCHIVER_MEMO TILLANDSIAS_ARCHIVER_BACKEND
-- @trace order:911-m7js, order:2118-tnut, order:2644-5mi4
--
-- archiver-check-memo.lua — memoise the plan-archiver ready-set check
-- (831-ezea) on exactly its inputs. Ported from scripts/archiver-check-memo.sh
-- (2644-5mi4) with a BYTE-IDENTICAL digest, so a memo set recorded by the shell
-- tool keeps hitting after the port.
--
-- WHY A MEMO (911-m7js). The check copies plan/, archives every completed
-- packet into the copy, diffs the ready set and grades archived rows — 16-20 s
-- on a fast host, 105 s on a slow one, on every gate, proportional to the
-- ledger. Its verdict depends on nothing but the ledger and the tool reading
-- it. A miss runs the check; a hit repeats a verdict the same bytes earned.
--
-- THE KEY, in this order, each part exactly as the shell tool emitted it:
--   1 the ledger by name and content, one "<sha256>  <path>" line per file:
--     plan/index.yaml, plan/archive/*.yaml, plan/index.d/*.yaml, byte-sorted
--     (the shell pinned LC_ALL=C because glob order is part of the key)
--   2 the instrument: "<path>\n<sha256>  -\n" per existing archiver/checker
--     file (964-9yyp added native-scratch-dir.sh, ORDER 560 the Lua worker)
--   3 "archiver-backend:<TILLANDSIAS_ARCHIVER_BACKEND or default>"
--   4 the plan binary, resolved through scripts/plan-binary-probe.sh (746-htj9):
--     "plan-build-id:<id>" plus `git ls-files -s` of its path dependencies and
--     Cargo.lock when it answers build-id (84f5d09b0: a real build embeds its
--     checkout path, so its BYTES differ per worktree); else
--     "plan-binary:<sha256>  -" (2118-tnut: content, never path+mtime); else
--     "plan-binary:none"
-- The digest is the sha256 of that stream.
--
-- THE MEMO (2118-tnut) is a SET of up to 64 verified digests in the COMMON git
-- dir, shared by every worktree of the clone; one worktree vouches for another
-- only when every input is byte-identical. It sits outside a linked worktree's
-- root, where fs.* may not reach, so its read and its atomic write go through
-- a two-line shell, as does hashing a plan binary that lives outside the tree.
--
-- Usage: tillandsias-plan script run scripts/lua/archiver-check-memo.lua -- digest|check|record
--   digest  -> ok:archiver-check-memo-digest:<sha256> (0)
--   check   -> ok:archiver-check-memoized:<d8> (0)
--            | refused:archiver-check-memo:miss:<reason> (1)
--   A miss is a house-grammar refusal, not the shell's bare miss:<reason>: an
--   INSTALLED plan binary (a forge, a fresh worktree whose probe finds no
--   target/release build) refuses a verdict word it does not know, and this
--   tool must run under every runner the fleet has (2620-vcrt).
--   record  -> ok:archiver-check-memo-recorded:<d8> (0)
--   TILLANDSIAS_ARCHIVER_MEMO=<path> overrides the memo file (fixtures).

local MEMO_KEEP = 64

local function say(line, code) verdict.emit(line, code) end

local verb = arg[1] or ""
if verb ~= "digest" and verb ~= "check" and verb ~= "record" then
    verdict.refused("archiver-check-memo", "usage: archiver-check-memo.lua -- digest|check|record")
end

local function git(args)
    local argv = { "git" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run{ argv = argv, timeout_ms = 30000 }
end

local top = git({ "rev-parse", "--show-toplevel" })
local ROOT = text.trim(top.stdout or "")
if not top.ok or ROOT == "" then say("refused:archiver-check-memo:miss:not-a-git-repo", 1) end
local cd = git({ "-C", ROOT, "rev-parse", "--path-format=absolute", "--git-common-dir" })
local GIT_COMMON = text.trim(cd.stdout or "")
if not cd.ok or GIT_COMMON == "" then say("refused:archiver-check-memo:miss:no-git-dir", 1) end
local MEMO = env.get("TILLANDSIAS_ARCHIVER_MEMO")
if MEMO == nil or MEMO == "" then MEMO = GIT_COMMON .. "/tillandsias-archiver-check.memo" end

-- The POSIX shell for the out-of-root touches: Git for Windows' own bash on a
-- native Windows runner (a bare `bash` there is WSL's), else bash (2246-fkea,
-- inlined: this tool runs from scratch copies that carry no lib/).
local SH
do
    local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
    local ep = text.trim(r.stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then SH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    SH = SH or "bash"
end
-- The script goes on stdin, its operands after `--`: the door refuses a
-- command string (`-c`), and an operand is never parsed as shell.
local function sh(script, args)
    local argv = { SH, "-s", "--" }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, cwd = ROOT, timeout_ms = 60000, stdin = script .. "\n" }
    if r.ok == nil then r.ok = false end
    return r
end

local function line_for(path)
    return hash.sha256(fs.read(path) or "") .. "  " .. path .. "\n"
end

local function yaml_files(dir)
    local out = {}
    local names, ok = fs.list(dir)
    if not ok then return out end
    -- fs.list answers regular files, byte-sorted: the C-locale glob order. A
    -- glob never matches a dotfile, so neither does this.
    for _, n in ipairs(names) do
        if n:sub(1, 1) ~= "." and n:sub(-5) == ".yaml" then out[#out + 1] = dir .. "/" .. n end
    end
    return out
end

local function is_file(path)
    if not fs.exists(path) then return false end
    local ok = pcall(fs.read, path)
    return ok
end

local function digest()
    local parts = {}
    -- 1 the ledger
    if is_file("plan/index.yaml") then parts[#parts + 1] = line_for("plan/index.yaml") end
    for _, dir in ipairs({ "plan/archive", "plan/index.d" }) do
        for _, f in ipairs(yaml_files(dir)) do parts[#parts + 1] = line_for(f) end
    end
    -- 2 the instrument
    for _, f in ipairs({ "scripts/archive-plan-packets.sh", "scripts/archive-plan-packets.lua",
        "scripts/archive-plan-packets.rb", "scripts/lua/check-archive-answerability.lua",
        "lib/lua/common/archive_tree_copy.lua",
        "scripts/native-scratch-dir.sh" }) do
        if is_file(f) then parts[#parts + 1] = f .. "\n" .. hash.sha256(fs.read(f) or "") .. "  -\n" end
    end
    -- 3 the backend
    local backend = env.get("TILLANDSIAS_ARCHIVER_BACKEND")
    if backend == nil or backend == "" then backend = "default" end
    parts[#parts + 1] = "archiver-backend:" .. backend .. "\n"
    -- 4 the plan binary, through the sanctioned probe
    local probe = sh('. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || exit 1\n'
        .. '[ -n "$p" ] && [ -e "$p" ] || exit 1\nprintf "%s" "$p"\n')
    local bin = text.trim(probe.stdout or "")
    if probe.ok and bin ~= "" then
        local b = proc.run{ argv = { bin, "build-id" }, cwd = ROOT, timeout_ms = 30000 }
        local bid = ((b.stdout or ""):gsub("\r", "")):gsub("\n+$", "")
        if bid:match("^%d+%.%d+%.%d+%+%x+$") and not bid:find("%u") then
            parts[#parts + 1] = "plan-build-id:" .. bid .. "\n"
            local ls = git({ "-C", ROOT, "ls-files", "-s", "--", "Cargo.lock", "crates/tillandsias-podman",
                "crates/tillandsias-msg", "crates/tillandsias-exec" })
            parts[#parts + 1] = ls.stdout or ""
        else
            local h = sh('if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi', { bin })
            if not h.ok then say("refused:archiver-check-memo:miss:plan-binary-unhashable", 1) end
            parts[#parts + 1] = "plan-binary:" .. (h.stdout or "")
        end
    else
        parts[#parts + 1] = "plan-binary:none\n"
    end
    return hash.sha256(table.concat(parts))
end

local d = digest()
if verb == "digest" then say("ok:archiver-check-memo-digest:" .. d, 0) end

local cur = sh('[ -r "$1" ] || exit 3\ncat -- "$1"', { MEMO })
local readable = cur.code == 0
local held = {}
if readable then
    for _, l in ipairs(text.lines(cur.stdout or "")) do if l ~= "" then held[#held + 1] = l end end
end

if verb == "check" then
    for _, l in ipairs(held) do
        if l == d then say("ok:archiver-check-memoized:" .. d:sub(1, 8), 0) end
    end
    say(readable and "refused:archiver-check-memo:miss:ledger-or-instrument-changed" or "refused:archiver-check-memo:miss:no-memo", 1)
end

-- record: drop d where it stood, append it, keep the newest MEMO_KEEP; write
-- through a temp file and rename, so a reader never sees a half-written set.
local keep = {}
for _, l in ipairs(held) do if l ~= d then keep[#keep + 1] = l end end
keep[#keep + 1] = d
local first = math.max(1, #keep - MEMO_KEEP + 1)
local body = {}
for i = first, #keep do body[#body + 1] = keep[i] .. "\n" end
local w = sh('tmp="$1.tmp.$$"\nprintf "%s" "$2" > "$tmp" && mv -f "$tmp" "$1"', { MEMO, table.concat(body) })
if not w.ok then say("refused:archiver-check-memo:miss:memo-unwritable", 1) end
say("ok:archiver-check-memo-recorded:" .. d:sub(1, 8), 0)
