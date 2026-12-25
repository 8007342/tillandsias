#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2764-gub9
--
-- test-check-podman-test-stub-hits.lua — the decider that keeps the gate's test runs off a real
-- podman (scripts/lua/check-podman-test-stub-hits.lua) answers each case by name.
--
--   1 every hit from a listed test: ok, with the hit count
--   2 a hit from a test NOT on the list: violation:...:unlisted, the test named
--   3 the list grew against its base: violation:...:list-grew, the new name named
--   4 the list shrank against its base: ok (shrinking is the point)
--   5 no hit log (the run was not armed): refused:...:not-armed, never ok
--   6 hits with no test name (a cargo-test run): counted, not judged
--
-- Verdict: ok:check-podman-test-stub-hits:<n> arms | violation:check-podman-test-stub-hits:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("check-podman-test-stub-hits")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local W = T:scratch("pstub")
local CHECK = ROOT .. "/scripts/lua/check-podman-test-stub-hits.lua"

fs.write(W.rel .. "/list.txt", "# header\nmod_a::uses_podman\nmod_b::also_podman\n")
fs.write(W.rel .. "/base.txt", "mod_a::uses_podman\nmod_b::also_podman\n")
fs.write(W.rel .. "/grown.txt", "mod_a::uses_podman\nmod_b::also_podman\nmod_c::new_one\n")
fs.write(W.rel .. "/shrunk.txt", "mod_a::uses_podman\n")

local function check(hits, list, base)
    local argv = { PLAN, "script", "run", CHECK, "--", W.rel .. "/" .. hits, W.rel .. "/" .. list }
    if base then argv[#argv + 1] = W.rel .. "/" .. base end
    argv.cwd, argv.timeout_ms = ROOT, 60000
    local r = T:run(argv)
    local out = text.trim(r.stdout or "")
    return r.code, out, out:match("[^\n]*$")
end

fs.write(W.rel .. "/ok.tsv", "mod_a::uses_podman\tvolume rm x\nmod_b::also_podman\tinfo\n")
local rc, out, last = check("ok.tsv", "list.txt", "base.txt")
T:arm("1 listed hits are ok, with the count", rc == 0 and last == "ok:podman-test-stub-hits:2 hits from 2 of 2 listed tests", out)

fs.write(W.rel .. "/unlisted.tsv", "mod_a::uses_podman\tinfo\nmod_z::sneaky\tvolume rm tillandsias-audio-p-default\n")
rc, out, last = check("unlisted.tsv", "list.txt", "base.txt")
T:arm("2 an unlisted test is red and named", rc == 1 and last == "violation:podman-test-stub-hits:unlisted:1"
    and out:find("mod_z::sneaky (volume rm tillandsias-audio-p-default)", 1, true) ~= nil, out)

rc, out, last = check("ok.tsv", "grown.txt", "base.txt")
T:arm("3 a list that grew against its base is red", rc == 1 and last == "violation:podman-test-stub-hits:list-grew:1"
    and out:find("mod_c::new_one", 1, true) ~= nil, out)

fs.write(W.rel .. "/one.tsv", "mod_a::uses_podman\tinfo\n")
rc, out, last = check("one.tsv", "shrunk.txt", "base.txt")
T:arm("4 a list that shrank is ok", rc == 0 and last == "ok:podman-test-stub-hits:1 hits from 1 of 1 listed tests", out)

rc, out, last = check("absent.tsv", "list.txt")
T:arm("5 no hit log is not-armed, never ok", rc == 1 and (last or ""):find("^refused:podman%-test%-stub%-hits:not%-armed:") ~= nil, out)

fs.write(W.rel .. "/anon.tsv", "unknown\tvolume rm tillandsias-imagegen-p-default\n")
rc, out, last = check("anon.tsv", "list.txt")
T:arm("6 unattributed hits are counted, not judged", rc == 0 and last == "ok:podman-test-stub-hits:1 hits from 0 of 2 listed tests, 1 unattributed"
    and out:find("1 hit(s) had no test name", 1, true) ~= nil, out)

T:finish()
