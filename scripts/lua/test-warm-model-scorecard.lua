#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2609-kncz, spec:inference-policy-router
--
-- test-warm-model-scorecard.lua — task 8.1 of linux-host-lemonade-relay.
-- The scorecard and prompt set are well-formed data, and the harness
-- (scripts/lua/bench-warm-model-scorecard.lua) behaves, against a FAKE lemond
-- (perl) bound to localhost. No model is loaded or run.
--
--   1 SCHEMA   the scorecard names the seven metrics, each with unit, method and
--              measured_by; device order npu, igpu, gpu, cpu; NPU bar relative to
--              the iGPU on the same host; harness default device cpu
--   2 PROMPTS  ~40 prompts, unique ids, every label a routable role that exists in
--              images/default/local-models-roles.json, every routable role covered
--   3 DRY      a dry run takes the lock, defaults to cpu, and sends no request
--   4 LOCK     with the bench lock held elsewhere it refuses and sends no request
--   5 NAME     a numeric URL (127.0.0.1) is refused
--   6 RUN      a run against the fake writes the table with the harness metrics,
--              external ones marked external, and the accuracy the fake implies
--   7 DEVICE   a device the fake did not place the model on is a violation
--   8 NOLOAD   the harness never called /load, /unload or /pull
--
-- Usage: tillandsias-plan script run scripts/lua/test-warm-model-scorecard.lua

local fixture = require "common.fixture"
local T = fixture.new("warm-model-scorecard")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end

-- 1 SCHEMA
local sc = yaml.parse(fs.read("plan/benchmarks/warm-model-scorecard.yaml"))
local want = { "routing_accuracy", "spec_rung1", "recall_at_5", "first_token_latency",
    "tokens_per_second", "resident_memory", "watts" }
local ids, complete = {}, true
for _, m in ipairs(sc.metrics or {}) do
    ids[#ids + 1] = m.id
    if not (m.unit and m.method and (m.measured_by == "harness" or m.measured_by == "external")) then complete = false end
end
T:arm("1a SCHEMA the seven metrics, in order", table.concat(ids, ",") == table.concat(want, ","), table.concat(ids, ","))
T:arm("1b SCHEMA each metric has unit, method, measured_by", complete)
T:arm("1c SCHEMA device order npu, igpu, gpu, cpu", table.concat(sc.device_order or {}, ",") == "npu,igpu,gpu,cpu")
T:arm("1d SCHEMA NPU bar is relative to the iGPU on the same host",
    sc.npu_bar and sc.npu_bar.relative_to == "igpu" and sc.npu_bar.same_host == true and #(sc.npu_bar.require or {}) > 0)
T:arm("1e SCHEMA harness default device is cpu", sc.harness_default_device == "cpu")

-- 2 PROMPTS
local ps = yaml.parse(fs.read(sc.prompt_set))
local roles_json = json.parse(fs.read("images/default/local-models-roles.json"))
local known = {}
for _, prof in pairs(roles_json.profiles) do for r in pairs(prof.roles) do known[r] = true end end
local routable, seen, per, ok_labels, uniq = {}, {}, {}, true, true
for _, r in ipairs(ps.routable_roles) do routable[r] = true; if not known[r] then ok_labels = false end end
for _, p in ipairs(ps.prompts) do
    if seen[p.id] then uniq = false end
    seen[p.id] = true
    if not routable[p.role] or not p.text or p.text == "" then ok_labels = false end
    per[p.role] = (per[p.role] or 0) + 1
end
local covered = true
for _, r in ipairs(ps.routable_roles) do if (per[r] or 0) < 3 then covered = false end end
T:arm("2a PROMPTS about 40 prompts", #ps.prompts >= 36 and #ps.prompts <= 48, #ps.prompts)
T:arm("2b PROMPTS ids unique", uniq)
T:arm("2c PROMPTS labels are routable roles from local-models-roles.json", ok_labels)
T:arm("2d PROMPTS every routable role has >= 3 prompts", covered)

-- The fake lemond: perl, bound to localhost on a free port, logging request lines.
if not fixture.which("perl") or not fixture.which("flock") or not fixture.which("curl") then
    T:skip("no-perl-flock-or-curl")
end
local d = T:scratch()
fs.write(d.rel .. "/fake.pl", [==[
use strict; use IO::Socket::INET;
my ($portfile, $log) = @ARGV;
my $s = IO::Socket::INET->new(LocalAddr => 'localhost', LocalPort => 0, Listen => 16, ReuseAddr => 1) or die "listen: $!";
open(my $pf, '>', "$portfile.tmp") or die; print $pf $s->sockport; close $pf; rename "$portfile.tmp", $portfile;
while (my $c = $s->accept) {
    my ($line, $len) = (scalar <$c>, 0);
    while (my $h = <$c>) { last if $h =~ /^\r?\n$/; $len = $1 if $h =~ /^content-length:\s*(\d+)/i; }
    my $body = ''; read($c, $body, $len) if $len;
    open(my $l, '>>', $log); print $l $line; close $l;
    my $out;
    if ($line =~ m{^GET \S*/health}) {
        $out = '{"status":"ok","all_models_loaded":[{"model_name":"fake-router","type":"llm","device":"cpu","loaded":true}]}';
    } elsif ($line =~ m{^POST \S*/chat/completions}) {
        $out = '{"choices":[{"message":{"role":"assistant","content":"CODE"}}],"usage":{"completion_tokens":2}}';
    } else { $out = '{}'; }
    print $c "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($out) . "\r\n\r\n$out";
    close $c;
}
]==])
local PORTF, LOG = d.abs .. "/port", d.abs .. "/requests.log"
local fake = proc.spawn({ argv = { "perl", d.abs .. "/fake.pl", PORTF, LOG }, timeout_ms = 600000 })
local port
for _ = 1, 100 do
    local r = proc.run({ argv = { "cat", PORTF } })
    if r.code == 0 and (r.stdout or ""):match("^%d+$") then port = r.stdout; break end
    proc.run({ argv = { "sleep", "0.05" } })
end
if not port then fake:kill(); T:refuse("fake-lemond-did-not-start") end
local URL = "http://localhost:" .. port .. "/api/v1"
local LOCK = d.abs .. "/bench.lock"
local function requests()
    local r = proc.run({ argv = { "cat", LOG } })
    return r.code == 0 and (r.stdout or "") or ""
end
local function harness(extra)
    local argv = { PLAN, "script", "run", "scripts/lua/bench-warm-model-scorecard.lua", "--", "--url", URL, "--lock", LOCK }
    for _, a in ipairs(extra) do argv[#argv + 1] = a end
    return T:run(argv)
end

-- 3 DRY
local r = harness({ "--dry-run" })
T:arm("3a DRY exits 0", r.code == 0, (r.stdout or "") .. (r.stderr or ""))
T:arm("3b DRY defaults to cpu", (r.stdout or ""):find("dry%-run:40%-prompts:cpu") ~= nil, r.stdout)
T:arm("3c DRY sends no request", requests() == "", requests())

-- 4 LOCK: another holder has it.
local other = proc.spawn({ argv = { "flock", LOCK, "sleep", "30" }, timeout_ms = 60000 })
proc.run({ argv = { "sleep", "0.3" } })
r = harness({ "--model", "fake-router" })
other:kill()
T:arm("4a LOCK held elsewhere: refused", r.code ~= 0 and (r.stdout or ""):find("bench%-lock%-not%-held") ~= nil, r.stdout)
T:arm("4b LOCK held elsewhere: no request sent", requests() == "", requests())

-- 5 NAME
r = T:run({ PLAN, "script", "run", "scripts/lua/bench-warm-model-scorecard.lua", "--",
    "--url", "http://127.0.0.1:" .. port .. "/api/v1", "--lock", LOCK, "--dry-run" })
T:arm("5 NAME a numeric URL is refused", r.code ~= 0 and (r.stdout or ""):find("url%-not%-a%-name") ~= nil, r.stdout)

-- 6 RUN
local OUT = d.rel .. "/table.md"
r = harness({ "--model", "fake-router", "--out", OUT })
T:arm("6a RUN exits 0 on cpu", r.code == 0 and (r.stdout or ""):find(":cpu") ~= nil, (r.stdout or "") .. (r.stderr or ""))
local tbl = fs.exists(OUT) and fs.read(OUT) or ""
-- The fake always answers CODE: 5 of 40 labels are CODE.
T:arm("6b RUN routing accuracy is what the fake implies (5/40)", tbl:find("| routing_accuracy | fraction | 0.125 |", 1, true) ~= nil, tbl)
T:arm("6c RUN external metrics are marked external", tbl:find("| spec_rung1 | fraction | external |", 1, true) ~= nil
    and tbl:find("| watts | W | external |", 1, true) ~= nil)
T:arm("6d RUN tok/s and first-token latency are measured", tbl:find("| tokens_per_second | tokens/s | null |", 1, true) == nil
    and tbl:find("| first_token_latency | seconds | null |", 1, true) == nil, tbl)
T:arm("6e RUN observed device recorded", tbl:find("observed in /health: cpu", 1, true) ~= nil)

-- 7 DEVICE
r = harness({ "--model", "fake-router", "--device", "gpu", "--out", d.rel .. "/gpu.md" })
T:arm("7 DEVICE a mismatched device is a violation", r.code ~= 0 and (r.stdout or ""):find("device%-mismatch") ~= nil, r.stdout)

-- 8 NOLOAD
local log = requests()
T:arm("8 NOLOAD no /load, /unload or /pull", log ~= "" and not log:find("/load") and not log:find("/unload") and not log:find("/pull"), log)

fake:kill()
T:finish()
