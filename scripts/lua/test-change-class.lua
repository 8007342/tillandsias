#!/usr/bin/env -S tillandsias-plan script run
-- inputs: build.sh Cargo.toml cheatsheets/test/litmus-fixture-writing.md crates/tillandsias-embed/build.rs crates/tillandsias-router-sidecar/Cargo.toml methodology/convergence.yaml methodology/litmus.yaml methodology.yaml openspec/litmus-bindings.yaml plan/index.yaml README.md scripts/build-sidecar.sh scripts/change-class.sh scripts/check-credential-channel.sh scripts/check-litmus-pin-claims.sh scripts/lua/check-script-exec-bits.lua scripts/common.sh scripts/cycle-preflight.sh scripts/gate-stamp.sh scripts/hooks/pre-push-local-gate.sh scripts/litmus-stdlib.sh scripts/local-ci.sh scripts/lua/check-fragment-status-loss.lua scripts/lua/check-litmus-yaml-parses.lua scripts/lua/test-gate-stamp.lua scripts/lua/test-gate-stamp-portable-digest.lua scripts/lua/test-gate-step-inputs.lua scripts/lua/test-litmus-kill-adjudicator.lua scripts/lua/test-litmus-missing-bound-test-reds.lua scripts/lua/test-litmus-parse-only-duplicate-key.lua scripts/lua/test-mode-only-regression-887-bz88.lua scripts/plan-binary-probe.sh scripts/run-litmus-test.sh scripts/test-gate-stamp-memoization.sh scripts/test-support/podman-mock.sh scripts/tillandsias-podman scripts/timing-log.sh scripts/with-tillandsias-builder.sh scripts/with-wsl2-builder.sh lib/lua/common/ crates/tillandsias-plan/ plan/index.d/
-- @trace order:765-xpct, order:2373-zter, order:2443-r9sm, order:2447-ywye, order:2713-24sg, spec:ci-release
-- @env PATH HOME
--
-- test-change-class.lua — fixture for scripts/change-class.sh, the gate's
-- change-class selector. Port of scripts/test-change-class.sh (2713-24sg): the
-- same 28 arms, plus a mutant of the subject. change-class.sh stays shell (the
-- gate sources it); each arm runs its functions in a scratch repo through the
-- POSIX shell.
--
-- THE FOUR FAIL-CLOSED PATHS ARE THE POINT, each with a NEGATIVE test (unknown
-- path -> FULL, unresolvable base -> FULL, build tooling -> FULL, last FULL run
-- stale or never -> refuse to skip) AND a CONTROL, because "always answers FULL"
-- passes every one of them and is useless.
--
-- The land queue exports TILLANDSIAS_CLASS_* around its gate (2373-zter,
-- 2443-r9sm); every arm strips that prefix and the other selector variables, so
-- each arm sets exactly what it means to test (2447-ywye).
--
--   MUTANT  a scaffold whose change-class.sh never compares the last-FULL age
--           to its bound answers LIGHT for ARM 6's stale tree: ARM 6 catches it.
--
-- Usage:   tillandsias-plan script run scripts/lua/test-change-class.lua
-- Verdict: ok:change-class:<n> arms | violation:change-class:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("change-class")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local UNSET = { "TILLANDSIAS_CLASS_*", "TILLANDSIAS_CHANGE_CLASS_REMOTE", "TILLANDSIAS_TRUNK_BRANCH",
    "TILLANDSIAS_FULL_GATE_MARKER", "TILLANDSIAS_FULL_GATE_MAX_AGE_S" }
local function now_s() return math.floor(time.now_ms() / 1000) end

local W -- the current scaffold: { rel, abs, marker }
local function put(rel, body)
    local dir = rel:match("^(.*)/[^/]+$")
    if dir then T:must{ "mkdir", "-p", W.abs .. "/" .. dir } end
    fs.write(W.rel .. "/" .. rel, body)
end
local function mark(v) fs.write(W.rel .. "/.git/tillandsias-last-full-gate", v .. "\n") end
local function unmark() T:must{ "rm", "-f", W.marker } end

-- scaffold: a repo on linux-next with a local origin/linux-next, the two real
-- scripts copied in (or a mutated change-class.sh), and a FRESH full-gate marker.
local function scaffold(name, change_class_src)
    local d = T:scratch(name)
    W = { rel = d.rel, abs = d.abs, marker = d.abs .. "/.git/tillandsias-last-full-gate" }
    T:must{ "mkdir", "-p", d.abs .. "/scripts" }
    fs.write(d.rel .. "/scripts/gate-stamp.sh", fs.read("scripts/gate-stamp.sh"))
    fs.write(d.rel .. "/scripts/change-class.sh", change_class_src or fs.read("scripts/change-class.sh"))
    T:must{ "git", "init", "-q", d.abs }
    for _, kv in ipairs({ { "user.email", "t@l" }, { "user.name", "t" }, { "commit.gpgsign", "false" } }) do
        T:must{ "git", "-C", d.abs, "config", kv[1], kv[2] }
    end
    fs.write(d.rel .. "/base.txt", "base\n")
    T:must{ "git", "-C", d.abs, "add", "-A" }
    T:must{ "git", "-C", d.abs, "commit", "-q", "-m", "base" }
    T:must{ "git", "-C", d.abs, "branch", "-M", "linux-next" }
    local head = text.trim(T:must{ "git", "-C", d.abs, "rev-parse", "HEAD" }.stdout or "")
    T:must{ "git", "-C", d.abs, "update-ref", "refs/remotes/origin/linux-next", head }
    mark(now_s())
end

-- sh(script, args, extra_env) -> rc, stdout, stderr, run in the scaffold.
local function sh(script, args, extra)
    local argv = { SH, "-s", "--" }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    local e = { TILLANDSIAS_FULL_GATE_MARKER = W.marker }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = proc.run{ argv = argv, cwd = W.abs, env = e, env_unset = UNSET, stdin = script, timeout_ms = 60000 }
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end
local WHY = ""
local function tier(...)
    local _, o, e = sh('. scripts/change-class.sh; change_class_tier "$@"\n', { ... })
    WHY = e
    return o
end
local function may(...)
    return (sh('. scripts/change-class.sh; change_class_may_skip "$1" "$2" "${@:3}"\n', { ... })) == 0
end
local function has(s, p) return s:find(p, 1, true) ~= nil end

-- ARM 1 + CONTROL: only plan/ and docs/ -> LIGHT.
scaffold("light")
put("plan/index.d/x.yaml", "packets: []\n"); put("docs/a.md", "# note\n")
local t = tier()
T:arm("ARM 1 (control): a change touching only plan/ and docs/ is LIGHT — the cheap tiers are reachable, so the FULL verdicts below mean something",
    t == "LIGHT", "'" .. t .. "' why: " .. WHY)

-- ARM 2 + CONTROL: scripts/ and openspec/ -> SCOPED; one crates/ path -> FULL.
scaffold("scoped")
put("scripts/helper.sh", "echo hi\n"); put("openspec/a.yaml", "spec: x\n")
t = tier()
T:arm("ARM 2 (control): scripts/ plus openspec/ is SCOPED", t == "SCOPED", "'" .. t .. "' why: " .. WHY)
put("crates/x/src/main.rs", "fn main() {}\n")
t = tier()
T:arm("ARM 2b: ONE crates/ path drags the same change from SCOPED to FULL — the tier is the union, not the majority", t == "FULL", "'" .. t .. "' why: " .. WHY)

-- ARM 3: an unknown path -> FULL.
scaffold("unknown")
put("some-unclassified-thing", "whatever\n")
t = tier()
T:arm("ARM 3: a path matching no class arm is FULL — 'other' by construction, never admitted to a cheap tier", t == "FULL", "'" .. t .. "' why: " .. WHY)

-- ARM 4: an unresolvable base ref -> FULL, and the reason says so.
scaffold("nobase")
t = tier("refs/heads/no-such-base-765")
T:arm("ARM 4: an unresolvable base ref is FULL and the evidence line names it as unresolved, not as an empty diff",
    t == "FULL" and has(WHY, "could not be resolved"), "'" .. t .. "' why: " .. WHY)

-- ARM 5: the gate's own deciders -> FULL, one case per glob group.
for _, self in ipairs({ "build.sh", "scripts/run-litmus-test.sh", "scripts/change-class.sh",
    "scripts/gate-steps.d/999-probe.step", "scripts/check-probe-765.sh", "scripts/hooks/probe-765.sh",
    "scripts/test-support/fake-765.sh", "openspec/litmus-bindings.yaml" }) do
    scaffold("self-" .. self:gsub("[/.]", "-"))
    local prev = ""
    if self == "scripts/change-class.sh" then prev = fs.read(W.rel .. "/" .. self) end
    put(self, prev .. "# touched\n")
    t = tier()
    T:arm("ARM 5: editing " .. self .. " is FULL, although build-scripts is otherwise a SCOPED class", t == "FULL", "'" .. t .. "' why: " .. WHY)
end

-- ARM 5b: a ci path is FULL though no tier names the class.
scaffold("ci-class")
put(".github/workflows/x.yml", "on: push\n")
t = tier()
T:arm("ARM 5b: a .github/ path is FULL although no tier names the 'ci' class — the allow-list direction handles an unnamed class without anyone having remembered it",
    t == "FULL", "'" .. t .. "' why: " .. WHY)

-- ARM 6 + 6b: a stale last-FULL run refuses to skip; the same tree fresh is LIGHT.
scaffold("stale")
put("plan/index.d/x.yaml", "packets: []\n")
mark(now_s() - 90000) -- 25h ago
t = tier()
T:arm("ARM 6: a LIGHT-qualifying change is FULL when the last FULL gate is 25h old — a branch cannot ride cheap tiers indefinitely",
    t == "FULL" and WHY:find("over the.*bound") ~= nil, "'" .. t .. "' why: " .. WHY)
mark(now_s())
t = tier()
T:arm("ARM 6b (control): the identical tree with a FRESH full run is LIGHT — arm 6 is measuring the age and nothing else", t == "LIGHT", "'" .. t .. "' why: " .. WHY)

-- ARM 7 + 7b: never had a full run, and a malformed marker, both read as never.
scaffold("never")
put("plan/index.d/x.yaml", "packets: []\n"); unmark()
t = tier()
T:arm("ARM 7: with NO full gate ever recorded the answer is FULL, reported as never rather than as an age of zero",
    t == "FULL" and has(WHY, "last-full=never"), "'" .. t .. "' why: " .. WHY)
scaffold("garbage")
put("plan/index.d/x.yaml", "packets: []\n"); mark("not-a-timestamp")
t = tier()
T:arm("ARM 7b: a MALFORMED marker reads as never, not as epoch 0 (which would be maximally stale) and not as 0 seconds ago (which would be maximally fresh)",
    has(WHY, "last-full=never"), "'" .. t .. "' why: " .. WHY)

-- ARM 8: an untracked crates/ file counts.
scaffold("untracked")
put("plan/index.d/x.yaml", "packets: []\n")
local before = tier()
put("crates/y/src/main.rs", "fn main() {}\n")
t = tier()
T:arm("ARM 8: an UNTRACKED crates/ file moves the tier from LIGHT to FULL — the gate covers the worktree, so the selector must too",
    before == "LIGHT" and t == "FULL", "before=" .. before .. " after=" .. t .. " why: " .. WHY)

-- ARM 9: the evidence line carries base, classes and last-full.
scaffold("evidence")
put("plan/index.d/x.yaml", "packets: []\n")
tier()
local miss = {}
for _, k in ipairs({ "base=", "classes=", "last-full=" }) do if not has(WHY, k) then miss[#miss + 1] = k end end
T:arm("ARM 9: the evidence line carries base, classes and last-full age — a reviewer can check the verdict without re-deriving it",
    #miss == 0, "missing " .. table.concat(miss, " ") .. " — got: " .. WHY)

-- THE SELECTOR'S DECISION (765-xpct slice 2): every arm has a skip/no-skip twin.
local KEEP = "\ngate-stamp-verify            599-4wzr  a stale stamp vouched for a tree nobody built\nsalvage-net-roundtrip        1315-4a7j a salvage-only push took the work lane\n"
scaffold("selector")
put("plan/index.d/x.yaml", "packets: []\n")
T:arm("S1: a plan-only change may SKIP a guard declaring specs+rust — the classes do not intersect",
    may("groundtruth-pins", KEEP, "specs", "rust"), "could not skip")
T:arm("S2: the same change may NOT skip a guard declaring plan-ledger — intersection blocks the skip",
    not may("fragment-status-loss", KEEP, "plan-ledger", "rust"), "skipped a guard that declares plan-ledger")
T:arm("S3: a keep-unconditional guard may never be skipped, even with no class intersection",
    not may("gate-stamp-verify", KEEP, "specs", "rust"), "a KEEP-UNCONDITIONAL guard was skippable")
local off = sh('. scripts/change-class.sh; change_class_may_skip g "" specs\n', {}, { TILLANDSIAS_CLASS_SELECTOR = "off" })
T:arm("S4: TILLANDSIAS_CLASS_SELECTOR=off refuses every skip — the whole feature has one switch", off ~= 0, "answered skip while OFF")
mark(now_s() - 90000)
T:arm("S5: with a stale last-FULL run nothing may be skipped, however unrelated the classes",
    not may("groundtruth-pins", KEEP, "specs", "rust"), "skipped with a 25h-old full gate")
unmark()
T:arm("S6: with no full gate ever recorded nothing may be skipped — a first run is the whole one",
    not may("groundtruth-pins", KEEP, "specs", "rust"), "skipped with no full gate ever recorded")

-- PATH NARROWING (765-xpct slice 2): the pair is the arm.
scaffold("narrow")
put("crates/other/src/main.rs", "fn main(){}\n")
T:arm("N1: a change to ANOTHER crate may be skipped by a guard keyed to crates/tillandsias-plan — this is the whole saving",
    may("pilot", "", "plan-ledger", "path:crates/tillandsias-plan/*"), "the narrowing is not applied")
T:must{ "rm", "-rf", W.abs .. "/crates/other" }
put("crates/tillandsias-plan/src/main.rs", "fn main(){}\n")
T:arm("N2: a change to crates/tillandsias-plan makes the same guard RUN — the glob narrows without blinding",
    not may("pilot", "", "plan-ledger", "path:crates/tillandsias-plan/*"), "the plan crate itself was skipped")

-- MUTANT: the subject with its freshness bound never consulted.
local src = fs.read("scripts/change-class.sh")
local site = 'if [ "$age" -gt "$CHANGE_CLASS_FULL_MAX_AGE_S" ]; then'
local s1, e1 = src:find(site, 1, true)
if not s1 then
    T:arm("MUTANT the mutation site exists in change-class.sh (else the mutant never applies)", false, "no '" .. site .. "'")
else
    scaffold("mutant", src:sub(1, s1 - 1) .. "if false; then" .. src:sub(e1 + 1))
    put("plan/index.d/x.yaml", "packets: []\n")
    mark(now_s() - 90000)
    t = tier()
    T:arm("MUTANT a change-class.sh that never checks the bound answers LIGHT for ARM 6's stale tree, so ARM 6 catches it",
        t == "LIGHT", "'" .. t .. "' why: " .. WHY)
end

T:finish()
