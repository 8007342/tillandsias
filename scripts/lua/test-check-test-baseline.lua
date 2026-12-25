#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:ci-release, order:2366-7zvv, order:2763-gz9t
--
-- test-check-test-baseline.lua — check-test-baseline reads a cargo-test transcript against a
-- list of known-red tests. No cargo runs. Since 2763-gz9t every scenario runs against
-- scripts/lua/check-test-baseline.lua AND the pre-port .sh side by side (the .sh read from
-- git: the live file while it exists, else the parent of the commit that deleted it), and
-- requires the same verdict line and exit from both, plus the same stderr report.
--
--   1 the listed failure alone is tolerated      2 an unlisted one is new-red
--   3 a listed test that passes is stale         4 both together: the new red first
--   5 a listed test not in the transcript, and 6 one that is ignored, are neither
--   7 the same name in another binary is not covered
--   8 no test results refuses                    9 the per-binary summary is not a test
--   10 a missing list refuses, never an empty one
--   11 the checkout's real transcripts under target/, when present: same verdict both sides
--
-- Usage: tillandsias-plan script run scripts/lua/test-check-test-baseline.lua
-- Verdict: ok:check-test-baseline:<n> arms | violation:...
local fixture = require "common.fixture"
local T = fixture.new("check-test-baseline")
local SH, ROOT, PLAN = fixture.posix_shell(), fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local d = T:scratch()
local SH_REL = "scripts/check-test-baseline.sh"
local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end
fs.write(d.rel .. "/old.sh", old_src)
local function both(from, list)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") }
    local a = proc.run{ argv = { SH, d.abs .. "/old.sh", "--from", from, "--list", list }, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    local b = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/check-test-baseline.lua", "--", "--from", from, "--list", list }, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    return a, b
end
local PROXY, BUMPED, BUMP_HOST = "proxy_cache_policy::", "bumped_origin_tls_and_signed_url_logs_fail_closed", "ssl_bump_is_step_scoped_to_one_exact_release_asset_host"
local STAYS = "a_real_packet_stays_answerable"
local PLAN_BIN = "     Running unittests src/lib.rs (target/debug/deps/tillandsias_plan-9459f657098fa92c)\n\n"
local PROXY_BIN = "     Running tests/proxy_cache_policy.rs (target/debug/deps/proxy_cache_policy-16b4029ff16a4a4c)\n\n"
local function full(stays, bumped)
    return "   Compiling tillandsias-plan v0.1.0 (/repo/crates/tillandsias-plan)\n    Finished `test` profile [unoptimized + debuginfo] target(s) in 1.25s\n" .. PLAN_BIN
        .. "running 2 tests\ntest answer::tests::epoch_formatting_is_correct ... ok\ntest answer::tests::" .. STAYS .. " ... " .. stays
        .. "\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.10s\n\n" .. PROXY_BIN .. "running 2 tests\ntest " .. BUMP_HOST .. " ... ok\ntest " .. BUMPED .. " ... " .. bumped
        .. "\n\ntest result: FAILED. 1 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n"
end
local function one(bin, name, result) return bin .. "running 1 test\ntest " .. name .. " ... " .. result .. "\n\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n" end
local SEEDED, OTHER = "\n" .. PROXY .. BUMPED .. "\n", PROXY .. BUMP_HOST .. "\n"
-- list: its text, or false for a list that is not there
local function arm(name, rc, prefix, transcript, list)
    fs.write(d.rel .. "/t.txt", transcript)
    if list then fs.write(d.rel .. "/list.txt", list) end
    local a, r = both(d.abs .. "/t.txt", d.abs .. (list and "/list.txt" or "/gone.txt"))
    local o = r.stdout or ""
    T:arm(name, r.code == rc and o:sub(1, #prefix) == prefix, "rc=" .. tostring(r.code) .. " " .. o .. (r.stderr or ""):sub(1, 300))
    T:arm(name .. " (parity with the .sh at " .. old_from .. ")",
        a.code == r.code and (a.stdout or "") == o and (a.stderr or "") == (r.stderr or ""),
        "sh rc=" .. tostring(a.code) .. " [" .. (a.stdout or "") .. "] | lua rc=" .. tostring(r.code) .. " [" .. o .. "]")
end
local V = ":test-baseline:"
arm("1 the listed failure alone is tolerated", 0, "ok" .. V .. "ran=4 new-red=0 tolerated=1 stale=0", full("ok", "FAILED"), SEEDED)
arm("2 an unlisted failure is a new regression, by name", 1, "fail" .. V .. "ran=4 new-red=1 tolerated=1 stale=0 first=tillandsias_plan::answer::tests::" .. STAYS, full("FAILED", "FAILED"), SEEDED)
arm("3 a listed test that now passes is stale, by name", 1, "fail" .. V .. "ran=4 new-red=0 tolerated=0 stale=1 first=" .. PROXY .. BUMPED, full("ok", "ok"), SEEDED)
arm("4 a new red and a stale entry: the new red first", 1, "fail" .. V .. "ran=4 new-red=2 tolerated=0 stale=1 first=" .. PROXY .. BUMPED, full("FAILED", "FAILED"), OTHER)
arm("5 a listed test not in the transcript is neither", 0, "ok" .. V .. "ran=1 new-red=0 tolerated=0 stale=0", one(PLAN_BIN, "answer::tests::epoch_formatting_is_correct", "ok"), SEEDED)
arm("6 a listed test that is ignored is neither", 0, "ok" .. V .. "ran=1 new-red=0 tolerated=0 stale=0", one(PROXY_BIN, BUMPED, "ignored, needs squid"), SEEDED)
arm("7 the same name in another binary is not covered", 1, "fail" .. V .. "ran=1 new-red=1 tolerated=0 stale=0 first=other_suite::" .. BUMPED,
    one("     Running tests/other_suite.rs (target/debug/deps/other_suite-deadbeefdeadbeef)\n\n", BUMPED, "FAILED"), SEEDED)
arm("8 a transcript with no test results refuses", 2, "fail" .. V .. "no-test-results=", "   Compiling tillandsias-plan v0.1.0\nerror[E0425]: cannot find value `nope` in this scope\nerror: could not compile `tillandsias-plan` (lib test)\n", SEEDED)
arm("9 the per-binary summary is not counted as a test", 0, "ok" .. V .. "ran=4 ", full("ok", "FAILED"), SEEDED)
arm("10 a missing list refuses rather than reading as empty", 2, "fail" .. V .. "missing-known-red=", full("ok", "FAILED"), false)
-- 11: the real transcripts a gate leaves under target/, judged by both against the real list.
-- 3088-6azv: target/ is shared, so a transcript is whatever the LAST gate left (a gate
-- killed mid-test leaves one with no results). Each is snapshotted into this fixture's
-- scratch before either side reads it, so both judge the same bytes. The arm asks
-- parity only: two identical refusals agree. A snapshot with no results is named, since
-- it compares refusals, not test lists.
local seen = 0
for i, t in ipairs{ "target/test-transcript-workspace-gate.log", "target/test-transcript-feature-gated-gate.log", "target/test-transcript-workspace.log" } do
    local body = fs.exists(t) and fs.read(t)
    if body then
        seen = seen + 1
        local snap = "/real-" .. i .. ".log"
        fs.write(d.rel .. snap, body)
        local a, b = both(d.abs .. snap, ROOT .. "/scripts/test-known-red.txt")
        T:arm("11 real " .. t .. " (snapshot): same verdict both sides", a.code == b.code and (a.stdout or "") == (b.stdout or ""),
            "sh rc=" .. tostring(a.code) .. " [" .. (a.stdout or "") .. "] | lua rc=" .. tostring(b.code) .. " [" .. (b.stdout or "") .. "]")
        if (b.stdout or ""):find(":test-baseline:no-test-results=", 1, true) then
            out.line("note: 11 " .. t .. " has no test results (left by an interrupted gate?): parity of the refusal only")
        end
    end
end
if seen == 0 then out.line("skip: 11 no real transcript under target/ (run a gate to produce one)") end
T:finish()
