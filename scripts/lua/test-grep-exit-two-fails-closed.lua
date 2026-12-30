#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2007-vy3p, order:2006-wahn
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-grep-exit-two-fails-closed.lua — a push or credential gate whose grep
-- FAILS (exit 2: a pattern this grep rejects, or a file it cannot read) must
-- refuse, never pass.
--
-- Found on macOS (2006-wahn): pre-push-local-gate.sh's attestation-grammar ERE
-- began '^(|...', BSD grep rejected the empty alternative with exit 2, and
-- `if grep -qv` read that as "no bad line", so the plan-only lane admitted
-- every line. The arms:
--   1 FORM      the old form really fails open: `if grep -qvE '^(|x)$'` takes
--               the pass branch on this host's grep
--   2 HELPER    the hook's _grep_refuses refuses on a match AND on exit 2, and
--               passes only on a clean miss
--   3 WIRED     the hook's attestation-grammar check goes through _grep_refuses
--   4 PURGE     check-purge-clears-vault-credentials.lua reports an unreadable
--               purge script as a violation; the pre-fix form skipped it and
--               answered ok
--   5 COMPILE   check-grep-patterns-compile.lua refuses a script holding the
--               old empty-alternative ERE and accepts the optional-group form
--   6 README    check-mo-full-attestations.lua refuses an unreadable exempt
--               README (the .sh-era pre-fix control retired with the .sh)
--
-- Usage: tillandsias-plan script run scripts/lua/test-grep-exit-two-fails-closed.lua

local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run("grep-exit-two-fails-closed", "git rev-parse --show-toplevel did not answer")
end
local REL = "target/plan-scratch/g2" .. tostring(math.random(1000, 9999))
fs.mkdir(REL)
local DIR = ROOT .. "/" .. REL
local HOOK = ROOT .. "/scripts/hooks/pre-push-local-gate.sh"
local PURGE = "scripts/lua/check-purge-clears-vault-credentials.lua"

local failed, passed = {}, 0
local function arm(name, cond, got)
    got = got and tostring(got):gsub("\n", " | ") or nil
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name .. (got and (" — " .. got) or ""))
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got))
        failed[#failed + 1] = name
    end
end
-- The script policy runs `bash <file>`, not `bash -c`, so each snippet is a file.
local nscript = 0
local function bash(script, cwd)
    nscript = nscript + 1
    local rel = REL .. "/s" .. nscript .. ".sh"
    fs.write(rel, script .. "\n")
    return proc.run({ argv = { "bash", ROOT .. "/" .. rel }, cwd = cwd or ROOT, timeout_ms = 60000 })
end

-- Mode 000 stops neither root nor native Windows. There the two unreadable-file
-- arms have no subject, and each says so.
local blocked = bash("f='" .. DIR .. "/no-read'; echo x > \"$f\"; chmod 000 \"$f\"; cat \"$f\"").code ~= 0
local function skip(name) out.line("skip: " .. name .. " — mode 000 does not stop this reader") end

fs.write(REL .. "/bad-line", "prose that breaks the grammar\n")

-- 1: the old form takes the pass branch when grep cannot compile its pattern.
-- '^(x' (an unmatched paren) is rejected by GNU and BSD grep alike, so this
-- arm holds on every host. '^(|x)$', the 2006-wahn form, is rejected only by
-- BSD grep; arm 5 proves the decider refuses it by its text everywhere.
local r1 = bash("if LC_ALL=C grep -qvE '^(x' '" .. DIR .. "/bad-line' 2>/dev/null; then echo refused; else echo passed; fi")
arm("1 FORM `if grep -qvE '^(x'` (a pattern grep cannot compile) takes the pass branch (exit 2 read as a clean miss)",
    text.trim(r1.stdout or "") == "passed", text.trim(r1.stdout or ""))

-- 2: the helper, extracted from the hook and run for real.
local helper = "eval \"$(sed -n '/^_grep_refuses() {/,/^}/p' '" .. HOOK .. "')\"; "
local function verdict_of(args)
    local r = bash(helper .. "if _grep_refuses " .. args .. " 2>/dev/null; then echo refuse; else echo pass; fi")
    return text.trim(r.stdout or "")
end
local m = verdict_of("-qE 'prose' '" .. DIR .. "/bad-line'")
local miss = verdict_of("-qE 'nothing-like-this' '" .. DIR .. "/bad-line'")
local badpat = verdict_of("-qvE '^(x' '" .. DIR .. "/bad-line'")
local unreadable = verdict_of("-qE 'x' '" .. DIR .. "/no-such-file'")
arm("2 HELPER _grep_refuses: match refuses, clean miss passes, bad pattern refuses, unreadable file refuses",
    m == "refuse" and miss == "pass" and badpat == "refuse" and unreadable == "refuse",
    "match=" .. m .. " miss=" .. miss .. " bad-pattern=" .. badpat .. " unreadable=" .. unreadable)

-- 3: the attestation-grammar check uses the helper.
local hook = fs.read(HOOK)
arm("3 WIRED the attestation-grammar check goes through _grep_refuses",
    hook:find("if _grep_refuses %-qvE '%^%(## %[0%-9%]") ~= nil
        and hook:find("grep %-qvE '%^%(|") == nil,
    "the hook's grammar line")

-- 4: the purge gate on a scratch repo with one unreadable purge script. The
-- guard is Lua; its door is confined to the repository it runs in, and the
-- scratch repo (cwd) is that repository, so the copied guard reads it.
local PLAN = require("common.fixture").named_plan_binary() or ""
if PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "" end
if PLAN == "" then
    PLAN = ROOT .. "/target/release/tillandsias-plan"
    if not fs.exists("target/release/tillandsias-plan") then PLAN = require("common.fixture").plan_binary() end
end
if PLAN == "" then verdict.could_not_run("grep-exit-two-fixture", "no plan binary: set TILLANDSIAS_PLAN_BIN or TILLANDSIAS_SCRIPT_RUNNER_BIN") end
local repo = DIR .. "/repo"
local GUARD_NAME = PURGE:match("[^/]+$")
local setup = table.concat({
    "set -e",
    "mkdir -p '" .. repo .. "/scripts'",
    "cp '" .. ROOT .. "/" .. PURGE .. "' '" .. repo .. "/" .. GUARD_NAME .. "'",
    "printf 'pub fn reset_state_once() -> i32 {\\n    keep();\\n}\\npub fn reset_guest_once() {}\\n' > '" .. repo .. "/soft.rs'",
    -- store-wide-podman: written to a scratch file for a grep to find; nothing runs it
    "printf '#!/bin/sh\\npodman system reset --force\\n' > '" .. repo .. "/scripts/wipe.sh'",
    "cd '" .. repo .. "' && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture",
    "chmod 000 '" .. repo .. "/scripts/wipe.sh'",
}, "\n")
local s = bash(setup)
if s.code ~= 0 then
    arm("4 PURGE fixture", false, s.stderr)
elseif not blocked then
    skip("4 PURGE")
else
    local function run_purge(script)
        local r = proc.run({
            argv = { PLAN, "script", "run", repo .. "/" .. script },
            cwd = repo,
            -- The runtime roots at TILLANDSIAS_REPO_ROOT when the caller set it
            -- (it passes to children): pin it to the scratch repo.
            env = { PATH = env.get("PATH") or "/usr/bin:/bin", TILLANDSIAS_REPO_ROOT = repo, TILLANDSIAS_PURGE_GUARD_SOFT_SRC = repo .. "/soft.rs" },
            timeout_ms = 60000,
        })
        return text.trim(r.stdout or ""), r.code
    end
    local now, now_rc = run_purge(GUARD_NAME)
    -- The pre-fix form, rebuilt from the guard by undoing the fix (an
    -- unreadable file skipped instead of reported), must answer ok.
    local src = fs.read(repo .. "/" .. GUARD_NAME)
    local pre_src, n = src:gsub('violations%[#violations %+ 1%] = f %.%. ":unreadable%-grep%-exit%-2"', "-- pre-fix: skipped")
    fs.write(repo .. "/pre-fix.lua", pre_src)
    local before, before_rc = run_purge("pre-fix.lua")
    arm("4 PURGE an unreadable purge script is a violation now, and the pre-fix form answered ok",
        n == 2 and now_rc == 1 and now:find("scripts/wipe.sh:unreadable-grep-exit-2", 1, true) ~= nil
            and before_rc == 0 and before:find("^ok:purge%-clears%-vault%-credentials") ~= nil,
        "now rc=" .. tostring(now_rc) .. " [" .. now .. "]; pre-fix (" .. n .. " edits) rc=" .. tostring(before_rc) .. " [" .. before .. "]")
end

-- 5: the pattern-compile decider, on a scratch tree, with a negative control.
local scan = DIR .. "/scan"
local function compile_verdict(line)
    local r = bash(table.concat({
        "mkdir -p '" .. scan .. "/scripts/hooks'",
        "printf '%s\\n' '#!/bin/sh' " .. line .. " > '" .. scan .. "/scripts/a.sh'",
        ". '" .. ROOT .. "/scripts/plan-binary-probe.sh'",
        "TILLANDSIAS_GREP_SCAN_ROOT='" .. scan .. "' \"$(resolve_plan_binary)\" script run '" .. ROOT .. "/scripts/lua/check-grep-patterns-compile.lua' 2>/dev/null",
    }, "\n"))
    return text.trim(r.stdout or ""), r.code
end
local bad_out, bad_rc = compile_verdict([["if grep -qvE '^(|## x)\$' f; then echo refuse; fi"]])
local unc_out, unc_rc = compile_verdict([["if grep -qvE '^(## x' f; then echo refuse; fi"]])
local good_out, good_rc = compile_verdict([["if grep -qvE '^(## x)?\$' f; then echo refuse; fi"]])
arm("5 COMPILE the decider refuses the '^(|' ERE on EVERY host (by its text: GNU grep compiles it) and an uncompilable one, and accepts the optional-group form",
    bad_rc == 1 and bad_out == "violation:grep-patterns-compile:scripts/a.sh:2"
        and unc_rc == 1 and unc_out == "violation:grep-patterns-compile:scripts/a.sh:2"
        and good_rc == 0 and good_out == "ok:grep-patterns-compile:1 patterns",
    "empty-alt rc=" .. tostring(bad_rc) .. " [" .. bad_out .. "]; uncompilable rc=" .. tostring(unc_rc) ..
        " [" .. unc_out .. "]; good rc=" .. tostring(good_rc) .. " [" .. good_out .. "]")

-- 6: the attestation checker's exempt README, unreadable. The checker is now
-- scripts/lua/check-mo-full-attestations.lua (2764-sbrf). The .sh-era arm also
-- rebuilt the PRE-FIX .sh (a bare `grep -q` that read grep's exit 2 as "no
-- marker") and showed it passing; that control proved the .sh fix and retired
-- with the .sh. The property it guarded is unchanged: an unreadable README is
-- REFUSED, never skipped. In Lua the read raises, so this also proves the
-- checker catches it as a named refusal rather than a script error.
local att = DIR .. "/att"
bash(table.concat({
    "set -e",
    "rm -rf '" .. att .. "'; mkdir -p '" .. att .. "/scripts/lua' '" .. att .. "/plan/mo-full-attestations.d'",
    "cp '" .. ROOT .. "/scripts/lua/check-mo-full-attestations.lua' '" .. att .. "/scripts/lua/'",
    -- 2779-h9hn: the checker requires common.mofull_host (and git, proc); the label is MO_FULL_HOST
    "mkdir -p '" .. att .. "/lib/lua/common' && cp '" .. ROOT .. "/lib/lua/common/mofull_host.lua' '" .. ROOT .. "/lib/lua/common/git.lua' '" .. ROOT .. "/lib/lua/common/proc.lua' '" .. ROOT .. "/lib/lua/common/shell.lua' '" .. att .. "/lib/lua/common/'",
    "printf '# grammar\\n    MO-FULL: COMPLETE <sha> <branch> <sha>\\n' > '" .. att .. "/plan/mo-full-attestations.d/README.md'",
    "cd '" .. att .. "' && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm f",
}, "\n"))
local function att_run()
    local r = proc.run({ argv = { PLAN, "script", "run", att .. "/scripts/lua/check-mo-full-attestations.lua" },
        cwd = att, env = { PATH = env.get("PATH") or "/usr/bin:/bin", TILLANDSIAS_REPO_ROOT = att, MO_FULL_HOST = "fixture-nonledger-host" }, timeout_ms = 60000 })
    return r.code, text.trim(r.stdout or "")
end
local ok_rc, ok_out = att_run()
bash("chmod 000 '" .. att .. "/plan/mo-full-attestations.d/README.md'")
local ur_rc, ur_out = att_run()
bash("chmod 644 '" .. att .. "/plan/mo-full-attestations.d/README.md'")
local readable = ok_rc == 0 and ok_out:find("^ok:mo%-full%-attestations") ~= nil
if not blocked then
    skip("6 README, the unreadable half")
    arm("6 README the same README, readable, passes", readable, "rc=" .. tostring(ok_rc) .. " [" .. ok_out .. "]")
else
arm("6 README an unreadable exempt README is refused (and the same README, readable, passes)",
    readable and ur_rc == 1 and ur_out == "violation:mo-full-attestations:1",
    "readable rc=" .. tostring(ok_rc) .. " [" .. ok_out .. "]; unreadable rc=" .. tostring(ur_rc) .. " [" .. ur_out .. "]")
end

bash("chmod -R u+rwx '" .. DIR .. "' 2>/dev/null; rm -rf '" .. DIR .. "'")
if #failed > 0 then
    verdict.emit("violation:grep-exit-two-fails-closed:" .. #failed .. "-failed", 1)
end
verdict.ok("grep-exit-two-fails-closed", passed .. " arms")
