#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:observability-convergence, order:2066-obsv, order:2372-snfs, order:2905-d3b5
--
-- test-convergence-dashboard.lua — update-convergence-dashboard.lua projects the signature records
-- into a dashboard, in markdown and JSON. Ported from the .sh of the same name (2372-snfs), which
-- rendered this checkout's own records and checked no trend when there were none. This renders nine
-- records of its own, into scratch.
--
--   1 markdown shape       2 JSON shape        3 the alert level at each threshold, and with no records
--   4 the 7-record trend   5 record fields     6 resource metrics
--   7 the spec it names as its source of truth 8 nothing is written under docs/convergence
--   9 a render in a checkout of its own: the fallback fields, the strips, a line that is no record,
--     an unchanged log, the retention of evidence bundles
--
-- Usage: tillandsias-plan script run scripts/lua/test-convergence-dashboard.lua
-- Verdict: ok:convergence-dashboard:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("convergence-dashboard")
local ROOT, PB = fixture.repo_root(), fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:convergence-dashboard:no-plan-binary", 3) end
local SUBJECT = ROOT .. "/scripts/lua/update-convergence-dashboard.lua"
local function rec(i, earned, ci)
    return '{"release_version":"v0.0.' .. i .. '","release_date":"2026-01-0' .. i .. '","source_commit":"c' .. i .. '","expected_total_cc":1000,"actual_earned_cc":' .. earned
        .. ',"residual_cc":' .. (1000 - earned) .. ',"max_residual_spec":"s","max_residual_reason":"r","evidence_bundle_ref":"e","centicolon_projection_ref":"p","ci_result":"' .. ci .. '","ci_run_id":"' .. i .. '"}\n'
end
-- The first two are outside the 7-record window, and would move both averages.
local HIST = { { 10, "FAIL" }, { 20, "FAIL" }, { 900, "PASS" }, { 910, "FAIL" }, { 920, "PASS" }, { 930, "PASS" }, { 940, "FAIL" }, { 950, "PASS" } }
local function render(last)
    local d, src = T:scratch(), ""
    for i, h in ipairs(HIST) do src = src .. rec(i, h[1], h[2]) end
    fs.write(d.rel .. "/s.jsonl", last and src .. rec(9, last, "PASS") or "")
    local r = proc.run{ argv = { PB, "script", "run", SUBJECT }, cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000, stdin = "",
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), SOURCE = d.abs .. "/s.jsonl", MD_OUT = d.abs .. "/d.md", JSON_OUT = d.abs .. "/d.json", SUMMARY_OUT = d.abs .. "/s.md",
            METRICS_SAMPLE = d.abs .. "/none.json", TERMINAL_PREVIEW = "0" } }
    local ok, j = pcall(function() return json.parse(fs.read(d.rel .. "/d.json")) end)
    return { rc = r.code, md = fs.exists(d.rel .. "/d.md") and fs.read(d.rel .. "/d.md") or "", j = ok and j or nil, why = "rc=" .. tostring(r.code) .. " " .. tostring(ok) .. " " .. (r.stderr or ""):sub(1, 400) }
end
local TRACKED = { "docs/convergence/centicolon-dashboard.md", "docs/convergence/centicolon-dashboard.json" }
local function clean() return not fs.exists(TRACKED[1]) and not fs.exists(TRACKED[2]) end
local before, x = clean(), render(960)
local J = x.j or {}
for _, s in ipairs{ "THIS FILE IS AUTO-GENERATED", "@trace spec:observability-convergence", "spec:knowledge-source-of-truth", "openspec/specs/knowledge-source-of-truth/spec.md", "## Refresh Policy", "## Signature Format",
    "## Alert Thresholds", "## Integration & Interpretation" } do
    T:arm("1 the markdown carries: " .. s, text.contains(x.md, s), x.why)
end
local function at(...)
    local v = J
    for _, k in ipairs{ ... } do
        if type(v) ~= "table" then return nil end
        v = v[k]
    end
    return v
end
local function list_len(v) return type(v) == "table" and #v or 0 end
T:arm("2a the JSON parses, with a timestamp and an alert level", x.rc == 0 and x.j and type(J.generated_at) == "string" and type(J.alert_level) == "string", x.why)
T:arm("2b it declares the 90 and 95 thresholds", at("alert_thresholds", "red_below_percent_closed") == 90 and at("alert_thresholds", "yellow_below_percent_closed") == 95, x.why)
T:arm("2c the contract names its spec, a 24 h cadence and ten fields", at("dashboard_contract", "integration", "source_of_truth") == "openspec/specs/knowledge-source-of-truth/spec.md"
    and at("dashboard_contract", "refresh_policy", "staleness_threshold_hours") == 24 and list_len(at("dashboard_contract", "signature_format", "fields")) >= 10, x.why)
for _, c in ipairs{ { 899, "red" }, { 900, "yellow" }, { 949, "yellow" }, { 950, "green" } } do
    local y = render(c[1])
    T:arm("3 " .. c[1] / 10 .. " percent closed is " .. c[2], y.j and y.j.alert_level == c[2], tostring(y.j and y.j.alert_level) .. " " .. y.why)
end
local none = render(nil)
T:arm("3 with no records it is unknown, and no trend is claimed", none.rc == 0 and none.j and none.j.alert_level == "unknown" and none.j.record_count == 0, none.why)
local function near(v, want) return type(v) == "number" and math.abs(v - want) < 0.01 end
T:arm("4a the pass rate is over the last seven records", J.record_count == 9 and near(at("trend_metrics", "pass_rate_7d_percent"), 500 / 7), tostring(at("trend_metrics", "pass_rate_7d_percent")))
T:arm("4b so is the coverage average", near(at("trend_metrics", "coverage_avg_7d_percent"), 93), tostring(at("trend_metrics", "coverage_avg_7d_percent")))
local lost, first = {}, at("history", 1) or {}
for _, k in ipairs{ "release", "date", "commit", "total_cc", "earned_cc", "residual_cc", "percent_closed", "worst_spec", "worst_reason", "evidence", "projection", "ci_result" } do
    if first[k] == nil then lost[#lost + 1] = k end
end
T:arm("5 a record carries every signature field", #lost == 0, table.concat(lost, " "))
local m = J.metrics or {}
T:arm("6 the metrics block is typed and names its source", type(m.cpu_percent) == "number" and type(m.memory_percent) == "number" and type(m.disk_percent) == "number" and type(m.sample_timestamp) == "string"
    and m.source == "tillandsias-metrics::DashboardSnapshot", x.why)
local spec = fs.read("openspec/specs/knowledge-source-of-truth/spec.md")
for _, s in ipairs{ "status: active", "code > specs > cheatsheets > docs", "CRDT-inspired monotonic convergence", "Convergence evidence bundles" } do
    T:arm("7 the source-of-truth spec says: " .. s, text.contains(spec, s), "gone")
end
T:arm("8 nothing is under docs/convergence, before or after", before and clean(), "a tracked dashboard exists")

-- 9. A checkout of its own, with every path left at its default.
local repo = T:git_repo("own")
local OUT = repo.rel .. "/target/convergence/"
fs.mkdir(repo.rel .. "/target/convergence")
local function own(log_text, extra)
    if log_text then fs.write(OUT .. "centicolon-signature.jsonl", log_text) end
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), TREND_CHUNK_WIDTH = "2", CONVERGENCE_DASHBOARD_NOW = "2026-09-26T12:34:56Z" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = proc.run{ argv = { PB, "script", "run", SUBJECT }, cwd = repo.abs, env_unset = { "TILLANDSIAS_*" }, env = e, timeout_ms = 60000, stdin = "" }
    local function get(f) return fs.exists(OUT .. f) and fs.read(OUT .. f) or "" end
    local ok, j = pcall(json.parse, get("centicolon-dashboard.json"))
    return { code = r.code, out = r.stdout or "", err = r.stderr or "", md = get("centicolon-dashboard.md"), json = get("centicolon-dashboard.json"), summary = get("summary.md"), j = ok and j or {} }
end
local OLD = '{"timestamp":"2026-09-01T11:21:12Z","version":"0.1","source_commit":"aaa","project_cc_total":990,"project_cc_earned":890,"ci_run_id":7,'
    .. '"top_project_residuals":[{"spec_or_obligation_id":"spec:x","reason":"why"}],"evidence_bundle_hash":"h","centicolon_projection_branch":"b"}\n'
local LOG = OLD .. '{"release_version":"v2","expected_total_cc":"1000","actual_earned_cc":"30","residual_cc":970.5,"max_residual_spec":"","top_residual_reasons":[{"reason":"rr"}],"ci_result":null}\n'
    .. '{"release_version":"v3","expected_total_cc":0}\n'
fs.write(OUT .. "resource-metrics.json", '{"cpu_percent":12.5,"psi_available":true,"sample_timestamp":"2026-01-01T00:00:00Z"}')
local a = own(LOG)
local h = a.j.history or {}
local o1, o2, o3 = h[1] or {}, h[2] or {}, h[3] or {}
T:arm("9a an older record's field names are read", o1.release == "0.1" and o1.date == "2026-09-01" and o1.worst_spec == "spec:x" and o1.worst_reason == "why" and o1.evidence == "h"
    and o1.projection == "b" and o1.ci_run_id == "7" and o1.residual_cc == 100 and near(o1.percent_closed, 89.899), a.json)
T:arm("9b counts written as strings, an empty field, and a null", o2.total_cc == 1000 and o2.percent_closed == 3 and o2.residual_cc == 970.5 and o2.worst_spec == "" and o2.worst_reason == "rr"
    and o2.ci_result == "n/a" and o2.commit == "unknown" and o2.date == "unknown", a.json)
T:arm("9c a budget of 0 is 0 percent, not a division", o3.percent_closed == 0 and o3.worst_reason == "n/a" and a.j.alert_level == "red", a.json)
local w = a.j.trend_windows or {}
T:arm("9d the strips break at the chunk width", a.j.sparkline_closed == "█▁▁" and a.j.sparkline_residual == "▁██" and #w == 2 and w[1].closed == "█▁" and w[1].residual == "▁█" and w[1].count == 2
    and w[1].start_release == "0.1" and w[1].start_commit == "aaa" and w[1].end_release == "v2" and w[2].index == 2 and w[2].count == 1 and w[2].start_release == "v3" and text.contains(a.md, "```text\n█▁\n▁\n```\n"), a.json)
T:arm("9e the latest record's table", text.contains(a.md, "| Release | `v3` |\n| Commit | `unknown` |\n| Closed | `0.0%` |\n| Residual cc | `0` |\n") and text.contains(a.md, "| Alert level | `red` (red < 90%, yellow < 95%) |"), a.md)
T:arm("9f the default source is shown without the checkout's path", a.j.source_file == "target/convergence/centicolon-signature.jsonl", tostring(a.j.source_file))
T:arm("9g a resource sample is carried, with zeroes for what it lacks", a.j.metrics and a.j.metrics.cpu_percent == 12.5 and a.j.metrics.psi_available == true and a.j.metrics.sample_timestamp == "2026-01-01T00:00:00Z"
    and a.j.metrics.disk_iops == 0, a.json)
T:arm("9h the summary is the markdown, and the verdict is last", a.summary == a.md and a.md ~= "" and a.out:find("^ok:convergence%-dashboard:records=3:") ~= nil, a.out)
T:arm("9i the preview goes to stderr, and 0 turns it off", text.contains(a.err, "█▁\n▁\n") and not text.contains(own(nil, { TERMINAL_PREVIEW = "0" }).err, "█"), a.err)
local b = own(nil, { CONVERGENCE_DASHBOARD_NOW = "2026-09-27T01:02:03Z" })
T:arm("9j an unchanged log keeps both files, stamp and all", b.code == 0 and b.md == a.md and b.json == a.json, b.out)
local c = own(OLD, { CONVERGENCE_DASHBOARD_NOW = "2026-09-27T01:02:03Z" })
T:arm("9k a changed log replaces both, with the new stamp", c.j.record_count == 1 and c.j.generated_at == "2026-09-27T01:02:03Z" and text.contains(c.md, "<!-- Last regenerated: 2026-09-27 at 01:02 UTC -->")
    and text.contains(c.md, "_Generated at 2026-09-27T01:02:03Z "), c.out)
for name, bad in pairs{ ["a cut line"] = OLD .. '{"release_version":"v9",', ["a list"] = OLD .. "[1]\n", ["a count that is no number"] = OLD .. '{"expected_total_cc":"many"}\n' } do
    local d = own(bad .. "\n" .. LOG)
    T:arm("9l " .. name .. " is refused by line, and nothing is replaced", d.code == 1 and d.out:find("^refused:convergence%-dashboard:bad%-record") ~= nil and d.err:find(" 2 of ", 1, true) ~= nil
        and d.md == c.md and d.json == c.json, d.out .. d.err)
end
local z = own(LOG, { TREND_CHUNK_WIDTH = "0" })
T:arm("9m a chunk width of 0 is refused", z.code == 1 and z.out:find("bad-chunk-width", 1, true) ~= nil, z.out)
for _, f in ipairs{ "evidence-bundle.json", "evidence-bundle-1.tar.gz", "evidence-bundle-2.json", "other.json" } do fs.write(OUT .. f, "x\n") end
for _, f in ipairs{ "evidence-bundle-1.tar.gz", "evidence-bundle-2.json", "other.json" } do T:must{ "touch", "-t", "202601010000", repo.abs .. "/target/convergence/" .. f } end
own(LOG)
T:arm("9n bundles older than 30 days go; a new one and other files stay", not fs.exists(OUT .. "evidence-bundle-1.tar.gz") and not fs.exists(OUT .. "evidence-bundle-2.json")
    and fs.exists(OUT .. "evidence-bundle.json") and fs.exists(OUT .. "other.json"), "wrong set")
T:must{ "rm", "-f", repo.abs .. "/target/convergence/centicolon-signature.jsonl" }
local e = own(nil, { MD_OUT = repo.abs .. "/new/dir/d.md", JSON_OUT = repo.abs .. "/new/dir/d.json" })
local ej = fs.exists(repo.rel .. "/new/dir/d.json") and fs.read(repo.rel .. "/new/dir/d.json") or ""
T:arm("9o with no log yet, empty lists stay lists, in a directory that was not there", e.code == 0 and text.contains(ej, '"history": []') and text.contains(ej, '"trend_windows": []')
    and text.contains(ej, '"latest": {}') and fs.exists(repo.rel .. "/new/dir/d.md"), e.out .. ej:sub(-200))
T:finish()
