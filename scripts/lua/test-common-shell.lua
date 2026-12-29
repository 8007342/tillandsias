#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2775-rq38, order:2815-heta
-- @env PATH HOME TMPDIR TILLANDSIAS_CS_SKEW_CHECKOUT
--
-- test-common-shell.lua — lib/lua/common/shell.lua runs embedded shell as a
-- FILE with empty stdin and `set -euo pipefail`, typed through common.proc;
-- its pilot (check-no-python-scripts.lua) refuses a shell that could not run
-- by name; and the raw-site ratchet only shrinks.
--
--   A  PREMISE: the raw `<shell> -s` form, body `cat >/dev/null; echo reached`,
--      never reaches line 2 (cat eats the script). Proves the broken world exists.
--   B  the same body through common.shell prints `reached`
--   C  `false | true` is failed (strict); the same body with strict=false is ran
--   D  args arrive verbatim (a space inside one); opts.stdin reaches the body
--   E  the body file is removed after it runs; must() raises naming the outcome
--   F  the pilot with no shell on PATH answers could-not-run:no-python-scripts:shell,
--      never refused:no-runnable-tillandsias-policy (which blamed the binary)
--   G-I the ratchet in a scratch root: ok / new refused / stale refused
--   J-K a consumer run from another repo runs its body (TMPDIR unset / not /tmp)
--   L  a plan binary without scratch.declare_temp, TMPDIR not /tmp: the named
--      could-not-run:common-shell:plan-binary-lacks-declare_temp, never script-error.
--      HERMETIC: the foreign repo is given a copy of THIS tree's lib/lua/common
--      (require resolves the cwd's repo first), so L measures this tree's
--      shell.lua, not whatever checkout the binary would fall back to.
--   0 STALE (before any arm): a plan binary not built from this tree's
--      crates/tillandsias-plan answers could-not-run:common-shell:stale-plan-binary
--      with a rebuild remedy (house skew probe); a planted skewed checkout is the
--      negative control.
--
-- GRAMMAR ok:common-shell:<n> arms | violation:common-shell:<n>-failed
local fixture = require "common.fixture"
local sh = require "common.shell"
local T = fixture.new("common-shell")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
-- 2815-heta (#2365 in the landing queue): arm L passed "ok:l:ran" on a binary
-- older than this tree. Probe the binary with the house skew probe
-- (lib-expert-capability.sh: build-id against source-revision, as
-- test-local-experts-every-lane.lua does) and refuse by name on a mismatch.
-- TILLANDSIAS_CS_SKEW_CHECKOUT points the probe at another checkout; arm 0 uses
-- it as the negative control.
local SKEW_CHECKOUT = env.get("TILLANDSIAS_CS_SKEW_CHECKOUT")
do
    local W0 = T:scratch("skew")
    fs.write(W0.rel .. "/skew.sh", '. "$1"\ntillandsias_expert_capability "$2" "$3" >/dev/null 2>&1\nprintf %s "${TILLANDSIAS_EXPERT_CAP_SKEW:-<unset>}"\n')
    local r = T:run{ fixture.posix_shell(), W0.abs .. "/skew.sh", ROOT .. "/images/default/lib-expert-capability.sh", PLAN, SKEW_CHECKOUT or ROOT,
        env_unset = { "TILLANDSIAS_EXPERT_*" }, timeout_ms = 60000 }
    local skew = text.trim(r.stdout or "")
    if skew ~= "none" then
        out.line("why: " .. PLAN .. " was not built from this checkout's crates/tillandsias-plan (skew: " .. skew
            .. "), so its runtime is not the one under test; remedy: toolbox run -c tillandsias-builder cargo build --release -p tillandsias-plan, then rerun")
        T:cleanup()
        verdict.could_not_run("common-shell:stale-plan-binary", "rebuild: cargo build --release -p tillandsias-plan")
    end
end
if SKEW_CHECKOUT then T:finish() end -- the negative control's child never reaches the arms
do
    local NW = T:scratch("skewneg")
    T:must{ "mkdir", "-p", NW.abs .. "/checkout/crates" }
    T:must{ "cp", "-R", ROOT .. "/crates/tillandsias-plan", NW.abs .. "/checkout/crates/tillandsias-plan" }
    local mrel = NW.rel .. "/checkout/crates/tillandsias-plan/src/main.rs"
    fs.write(mrel, fs.read(mrel) .. "\n// 2815-heta stale-binary negative control\n")
    local child = T:run{ PLAN, "script", "run", "scripts/lua/test-common-shell.lua", cwd = ROOT, timeout_ms = 120000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_CS_SKEW_CHECKOUT = NW.abs .. "/checkout" } }
    local cout = child.stdout or ""
    T:arm("0 STALE a binary built from other sources refuses could-not-run:common-shell:stale-plan-binary, no arm runs",
        child.code == 3 and cout:find("could-not-run:common-shell:stale-plan-binary", 1, true) ~= nil and not cout:find("FAIL", 1, true),
        "rc=" .. tostring(child.code) .. " " .. cout:sub(-300))
end
local BODY = "cat >/dev/null\necho reached\n"

-- A
local raw = proc.run{ argv = { sh.posix_shell(), "-s" }, stdin = BODY, timeout_ms = 20000 }
T:arm("A PREMISE the raw -s form loses line 2 to a stdin-reading child", not (raw.stdout or ""):find("reached", 1, true),
    "raw stdout: " .. tostring(raw.stdout))
-- B
local b = sh.run("stdin-eater", BODY)
T:arm("B through common.shell the body reaches line 2", b.outcome == "ran" and (b.stdout or ""):find("reached", 1, true) ~= nil,
    "outcome=" .. tostring(b.outcome) .. " stdout=" .. tostring(b.stdout))
-- C
local c1 = sh.run("pipe", "false | true\necho after\n")
local c2 = sh.run("pipe-lax", "false | true\necho after\n", { strict = false })
T:arm("C a failing producer is failed under strict, ran without it",
    c1.outcome == "failed" and not (c1.stdout or ""):find("after", 1, true) and c2.outcome == "ran",
    "strict=" .. tostring(c1.outcome) .. " lax=" .. tostring(c2.outcome))
-- D
local d1 = sh.run("args", 'printf "<%s>" "$@"\n', { args = { "a b", "c" } })
local d2 = sh.run("stdin", "cat\n", { stdin = "given\n" })
T:arm("D args arrive verbatim and opts.stdin reaches the body",
    d1.stdout == "<a b><c>" and d2.stdout == "given\n", "args=" .. tostring(d1.stdout) .. " stdin=" .. tostring(d2.stdout))
-- E
local files = scratch.list((scratch.root() and (function()
    local leaf
    for _, dname in ipairs(select(2, scratch.list(".")) or {}) do if dname:find("^common%-shell%-") then leaf = dname end end
    return leaf
end)()) or ".")
local ok_must, err_must = pcall(sh.must, "boom", "exit 7\n")
T:arm("E body files are removed; must() raises naming the outcome",
    #(files or {}) == 0 and not ok_must and tostring(err_must):find("failed", 1, true) ~= nil,
    "leftover files=" .. #(files or {}) .. " must err=" .. tostring(err_must))
-- F: a PATH holding git, and a cargo that is `true` (the pilot runs cargo
-- build before its probe), but no bash, so the probe's shell is what cannot
-- start. cargo is stubbed: a REAL cargo here builds the policy binary when it
-- is stale, and with no linker on this PATH that answers build-failed before
-- the shell is reached (macuahuitl, land run 296; fresh on yoga, so green here).
local W = T:scratch("noshell")
fs.mkdir(W.rel .. "/bin")
local gat, tat = fixture.which("git"), fixture.which("true")
if not gat or not tat then T:refuse("setup:no-git-or-true") end
T:must{ "ln", "-s", gat, W.abs .. "/bin/git" }
T:must{ "ln", "-s", tat, W.abs .. "/bin/cargo" }
local f = T:run{ PLAN, "script", "run", "scripts/lua/check-no-python-scripts.lua", cwd = ROOT, timeout_ms = 300000,
    env = { PATH = W.abs .. "/bin", HOME = env.get("HOME") or W.abs, TILLANDSIAS_REPO_ROOT = ROOT } }
local fo = (f.stdout or "") .. (f.stderr or "")
T:arm("F the pilot with no shell on PATH answers could-not-run naming the shell",
    f.code == 3 and fo:find("could-not-run:no-python-scripts:shell:", 1, true) ~= nil
        and not fo:find("refused:no-runnable-tillandsias-policy", 1, true),
    "rc=" .. tostring(f.code) .. " " .. fo:sub(-300))

-- G-I: the ratchet in its own scratch root
local R = T:scratch("ratchet")
fs.mkdir(R.rel .. "/scripts"); fs.mkdir(R.rel .. "/scripts/lua"); fs.mkdir(R.rel .. "/scripts/portability")
local RAW = 'local r = proc.run{ argv = { SH, "' .. '-s" }, stdin = "echo" }\n'
fs.write(R.rel .. "/scripts/lua/test-old.lua", RAW)
fs.write(R.rel .. "/scripts/lua/check-good.lua", "local sh = require 'common.shell'\n")
fs.write(R.rel .. "/scripts/lua/check-curl.lua", 'local r = proc.run{ argv = { CURL, "' .. '-s", "x" } }\n')
fs.write(R.rel .. "/scripts/portability/raw-shell-sites-floor.txt", "# floor\nscripts/lua/test-old.lua\n")
local function ratchet()
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-raw-shell-sites-ratchet.lua", cwd = R.abs,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") or R.abs, TILLANDSIAS_REPO_ROOT = R.abs }, timeout_ms = 60000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local gc, go = ratchet()
T:arm("G the floor as it stands is ok; a curl -s and an adopter are not listed",
    gc == 0 and go:find("ok:raw-shell-sites-ratchet:1 listed", 1, true) ~= nil, "rc=" .. tostring(gc) .. " " .. go:sub(-300))
fs.write(R.rel .. "/scripts/lua/check-new.lua", RAW)
local hc, ho = ratchet()
T:arm("H a NEW raw -s file is refused by name", hc == 1 and ho:find("1-new:0-stale", 1, true) ~= nil and ho:find("check-new.lua", 1, true) ~= nil,
    "rc=" .. tostring(hc) .. " " .. ho:sub(-300))
T:run{ "rm", "-f", R.abs .. "/scripts/lua/check-new.lua" }
fs.write(R.rel .. "/scripts/lua/test-old.lua", "local sh = require 'common.shell'\n")
local ic, io_ = ratchet()
T:arm("I a FIXED file left in the floor is refused (stale)", ic == 1 and io_:find("0-new:1-stale", 1, true) ~= nil,
    "rc=" .. tostring(ic) .. " " .. io_:sub(-300))


-- J (2780-6qj5): a consumer that declares no TMPDIR, run from ANOTHER
-- repository (the runner roots there, so common.shell takes its fallback),
-- runs its body instead of dying with refused:script-error.
local JR = T:git_repo()
local JD = T:scratch("consumer")
fs.write(JD.rel .. "/consumer.lua", '-- @env PATH\nlocal sh = require "common.shell"\n' ..
    'local r = sh.run("j", "echo reached\\n")\nverdict.emit("ok:j:" .. tostring(r.outcome), 0)\n')
local jr = proc.run{ argv = { PLAN, "script", "run", JD.abs .. "/consumer.lua" }, cwd = JR.abs,
    env = { PATH = env.get("PATH"), PWD = JR.abs, HOME = JR.abs }, timeout_ms = 60000 }
T:arm("J a consumer without TMPDIR, run from another repo, runs its body", jr.code == 0 and (jr.stdout or ""):find("ok:j:ran", 1, true) ~= nil,
    "rc=" .. tostring(jr.code) .. " " .. tostring(jr.stdout):sub(1, 200))
-- K (2801-i2bv): the same consumer with TMPDIR set to a dir that is NOT /tmp
-- (macOS's /var/folders/... shape) still runs its body. common.shell's "/tmp"
-- fallback was the temp root only on Linux, so J passed there and died on
-- darwin; this arm makes Linux see it too.
local KT = T:scratch("ktmp")
local kr = proc.run{ argv = { PLAN, "script", "run", JD.abs .. "/consumer.lua" }, cwd = JR.abs,
    env = { PATH = env.get("PATH"), PWD = JR.abs, HOME = JR.abs, TMPDIR = KT.abs }, timeout_ms = 60000 }
T:arm("K a consumer run from another repo with TMPDIR not /tmp runs its body", kr.code == 0 and (kr.stdout or ""):find("ok:j:ran", 1, true) ~= nil,
    "rc=" .. tostring(kr.code) .. " " .. tostring(kr.stdout):sub(1, 200) .. " " .. tostring(kr.stderr):sub(1, 200))
-- L (2815-heta): a plan binary from before scratch.declare_temp, on a host whose
-- TMPDIR is not /tmp, answers a named could-not-run with a rebuild remedy.
-- HERMETIC: the foreign repo carries THIS tree's lib/lua/common, which the
-- runtime's require resolves from the cwd's repo before the script's, so L
-- measures this tree's shell.lua whatever checkout the binary would fall back to.
T:must{ "mkdir", "-p", JR.abs .. "/lib/lua" }
T:must{ "cp", "-R", ROOT .. "/lib/lua/common", JR.abs .. "/lib/lua/common" }
-- The legacy runtime is planted IN the script, so L holds whatever binary runs it
-- (the gate's fresh build, the shared plan-lane build): declare_temp is removed,
-- and declare refuses an absolute path outside /tmp as the pre-2801-i2bv
-- declare did. A fresh binary's declare accepts temp_dir() (KT here), so
-- removing declare_temp alone reached the body (rc=0 ok:l:ran in run316).
fs.write(JD.rel .. "/legacy.lua", '-- @env PATH\nscratch.declare_temp = nil\n' ..
    'local real_declare = scratch.declare\n' ..
    'scratch.declare = function(p, ...)\n' ..
    -- Refuse every declare: the consumer repo has no target/plan-scratch (yet
    -- a checkout under /tmp, as on the queue host in run318, accepted it and
    -- never reached the fallback: ok:l:ran), and the pre-2801-i2bv runtime on
    -- macOS (temp root $TMPDIR) refused /tmp/plan-shell too.
    '    if type(p) == "string" then\n' ..
    '        error("scratch.declare: " .. p .. " is outside the repo and the temp root (legacy runtime)")\n' ..
    '    end\n' ..
    '    return real_declare(p, ...)\n' ..
    'end\n' ..
    'local sh = require "common.shell"\n' ..
    'local r = sh.run("l", "echo reached\\n")\nverdict.emit("ok:l:" .. tostring(r.outcome), 0)\n')
local lr = proc.run{ argv = { PLAN, "script", "run", JD.abs .. "/legacy.lua" }, cwd = JR.abs,
    env = { PATH = env.get("PATH"), PWD = JR.abs, HOME = JR.abs, TMPDIR = KT.abs }, timeout_ms = 60000 }
local lo = (lr.stdout or "") .. (lr.stderr or "")
T:arm("L a binary lacking declare_temp is a named could-not-run with a rebuild remedy",
    lr.status == "exited" and lr.code == 3 and lo:find("could-not-run:common-shell:plan-binary-lacks-declare_temp", 1, true) ~= nil
        and lo:find("rebuild tillandsias-plan", 1, true) ~= nil and not lo:find("script-error", 1, true),
    "rc=" .. tostring(lr.code) .. " " .. lo:sub(1, 400))
T:finish()
