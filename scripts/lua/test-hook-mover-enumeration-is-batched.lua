#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_HOOK_SRC
-- @trace spec:ci-release, order:1307-kic6
--
-- test-hook-mover-enumeration-is-batched.lua — the pre-push hook's "which paths
-- moved since the stamp" enumeration must not spawn a shell PER FILE. Lua port
-- of the .sh fixture.
--
-- Measured 2026-09-20 over a 7073-file tree: per-file `xargs -I{} sh -c` cost
-- ~18 min on yolanda (MSYS) and 3.9 s on macuahuitl; the batched form 2.3 s.
-- The hook is shared by every host, so this is not Windows-only. It pins the
-- SHAPE, not a duration (a timing assertion would be flaky on the floor tier):
--   1 no per-file `xargs -I{} sh -c` spawn
--   2 the batched `xargs -0 -r sh -c 'find "$@"` enumeration is present
--   3 no truncating `head` inside the pipeline (pipefail inverts its status)
--   4 truncation happens after capture
--   5-8 BEHAVIOURAL: the idiom names newer tracked and untracked files, and
--       neither an ignored newer file (the stamp does not cover it) nor an older one
-- Comments are stripped before the scans: the hook's own comment quotes the
-- forbidden idiom.
--
-- Usage: tillandsias-plan script run scripts/lua/test-hook-mover-enumeration-is-batched.lua
-- Verdict: ok:hook-mover-enumeration-is-batched:all | violation:hook-mover-enumeration-is-batched:<n>-failed

local NAME = "hook-mover-enumeration-is-batched"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local HOOK = env.get("TILLANDSIAS_HOOK_SRC")
if not HOOK or HOOK == "" then HOOK = "scripts/hooks/pre-push-local-gate.sh" end
local ok_h, body = pcall(fs.read, HOOK)
if not ok_h or not body then verdict.emit("blocked:" .. NAME .. ":no-hook:" .. HOOK, 1) end

local code = {}
for _, l in ipairs(text.lines(body)) do code[#code + 1] = (l:gsub("#.*", "")) end
local function any(pred) for _, l in ipairs(code) do if pred(l) then return true end end return false end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. tostring(got)) or "")); failed[#failed + 1] = name end
end

arm("1 no per-file 'xargs -I{} sh -c' spawn in the hook",
    not any(function(l) return l:find("xargs[^|]*%-I{}[^|]*sh %-c") ~= nil end))
arm("2 the enumeration batches paths into find as arguments",
    any(function(l) return l:find([[xargs -0 -r sh -c 'find "$@"]], 1, true) ~= nil end))
arm("3 no truncating 'head' inside the enumeration pipeline",
    not any(function(l) return l:find("xargs.*|%s*head ") ~= nil end))
arm("4 truncation happens after capture",
    any(function(l) return l:find("awk 'NF && NR <= 12'", 1, true) ~= nil end))

-- BEHAVIOURAL: a throwaway repo, a stamp, then newer tracked/untracked/ignored files.
local REL = "target/plan-scratch/hook-movers-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/ignored")
local function git(...) return proc.run({ argv = { "git", "-C", W, ... }, timeout_ms = 30000 }) end
git("init", "-q")
fs.write(REL .. "/.gitignore", "ignored/\n")
fs.write(REL .. "/tracked-old.txt", "a\n")
git("add", "-A"); git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init")
fs.write(REL .. "/.stamp", "s\n")
proc.run({ argv = { "sleep", "1" }, timeout_ms = 10000 })
fs.write(REL .. "/tracked-new.txt", "b\n")
fs.write(REL .. "/untracked-new.txt", "c\n")
fs.write(REL .. "/ignored/ignored-new.txt", "d\n")
-- The hook's exact idiom, run by a shell from a file (proc.run takes no `sh -c` string).
fs.write(REL .. "/movers.sh", table.concat({
    "git ls-files -z --cached --others --exclude-standard 2>/dev/null \\",
    [[  | xargs -0 -r sh -c 'find "$@" -maxdepth 0 -newer "$0" -type f -print' .stamp 2>/dev/null]],
}, "\n") .. "\n")
local r = proc.run({ argv = { fixture.posix_shell(), "movers.sh" }, cwd = W, timeout_ms = 60000,
    env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
local mov = r.stdout or ""
proc.run({ argv = { "rm", "-rf", W } })

-- Whole lines: "untracked-new.txt" contains "tracked-new.txt", so a substring
-- match (the .sh's `case *tracked-new.txt*`) could not fail arm 5 alone.
local lines = {}
for _, l in ipairs(text.lines(mov)) do lines[(text.trim(l):gsub("^%./", ""))] = true end
local function named(f) return lines[f] == true end
arm("5 BEHAVIOURAL a newer TRACKED file is named", named("tracked-new.txt"), mov)
arm("6 BEHAVIOURAL a newer UNTRACKED file is named", named("untracked-new.txt"), mov)
arm("7 BEHAVIOURAL a newer IGNORED file is NOT named", not named("ignored-new.txt"), mov)
arm("8 BEHAVIOURAL an older file is not named", not named("tracked-old.txt"), mov)

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":all", 0)
