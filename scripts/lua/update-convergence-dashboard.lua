#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:observability-convergence, spec:versioning, spec:spec-traceability, spec:knowledge-source-of-truth, gap:OBS-008, gap:OBS-012, order:1191-vrjf, order:2066-obsv, order:2905-d3b5
-- @env SOURCE MD_OUT JSON_OUT SUMMARY_OUT METRICS_SAMPLE TITLE SERIES_NAMESPACE SERIES_LABEL EMPTY_HINT TERMINAL_PREVIEW TREND_CHUNK_WIDTH CONVERGENCE_DASHBOARD_NOW
-- @read-env SOURCE METRICS_SAMPLE
--
-- update-convergence-dashboard.lua — render the CentiColon dashboard from the append-only
-- signature log: markdown for people, JSON for agents. (Port of the .sh of the same name.)
--
-- Both land under target/convergence/ (gitignored) unless MD_OUT/JSON_OUT say otherwise.
-- The dashboard is a local projection, never committed (2066-obsv); the published view of
-- release evidence is the observatorium site.
--
-- Usage: tillandsias-plan script run scripts/lua/update-convergence-dashboard.lua
-- Env:   SOURCE MD_OUT JSON_OUT SUMMARY_OUT METRICS_SAMPLE  paths; every output is inside the checkout
--        TITLE SERIES_NAMESPACE SERIES_LABEL EMPTY_HINT     wording
--        TERMINAL_PREVIEW=0      no sparkline on stderr
--        TREND_CHUNK_WIDTH       records on one sparkline (32)
--        CONVERGENCE_DASHBOARD_NOW  the clock, pinned by a test (UTC, 2026-09-26T12:34:56Z)
-- Verdict: ok:convergence-dashboard:records=<n>:<markdown path>
--        | refused:convergence-dashboard:<why>   nothing was published
--
-- A log line that is not a JSON record is a refusal. The .sh lost that error inside a
-- process substitution and published the records above the line as if they were all.

local fixture = require "common.fixture"
local ROOT = fixture.repo_root()
local TARGET = ROOT .. "/target/convergence"
local function set(name, default) local v = env.get(name); if v and v ~= "" then return v end return default end
local function refuse(why, detail, remedy)
    log.raw("  why: " .. detail); log.raw("  remedy: " .. remedy)
    verdict.emit("refused:convergence-dashboard:" .. why, 1)
end
local function run(...) return proc.run{ argv = { ... }, timeout_ms = 60000 } end
local function must(...)
    local r = run(...)
    if r.status ~= "exited" or r.code ~= 0 then
        refuse("write-failed", table.concat({ ... }, " ") .. " failed: " .. text.trim(r.stderr or tostring(r.status)), "free the path or the disk it names, then render again")
    end
end
local function has_bytes(path) return run("test", "-s", path).code == 0 end

local SOURCE = set("SOURCE", TARGET .. "/centicolon-signature.jsonl")
local MD_OUT = set("MD_OUT", TARGET .. "/centicolon-dashboard.md")
local JSON_OUT = set("JSON_OUT", TARGET .. "/centicolon-dashboard.json")
local SUMMARY_OUT = set("SUMMARY_OUT", TARGET .. "/summary.md")
local METRICS = set("METRICS_SAMPLE", TARGET .. "/resource-metrics.json")
local TITLE = set("TITLE", "Progression Trends")
local NAMESPACE = set("SERIES_NAMESPACE", "local_development")
local LABEL = set("SERIES_LABEL", "Local Development")
local HINT = set("EMPTY_HINT", "Run ./build.sh --ci-full after the signature writer is active to populate history.")
local WIDTH = tonumber(set("TREND_CHUNK_WIDTH", "32"))
if not WIDTH or WIDTH < 1 or WIDTH % 1 ~= 0 then
    refuse("bad-chunk-width", "TREND_CHUNK_WIDTH is not a whole number above 0", "unset it, or give the records wanted on one line")
end
local RED, YELLOW = 90, 95 -- percent closed

-- ── the records ─────────────────────────────────────────────────────────────
-- The first field that holds a value. As in the .sh, null and false are no value.
local function first(...)
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if v ~= nil and v ~= json.null and v ~= false and type(v) ~= "userdata" then return v end
    end
end
local function str(v) if type(v) == "table" then return json.encode(v) end return tostring(v) end
-- A number as people write it: 990, not 990.0.
local function num(v) if v == math.floor(v) then return string.format("%d", v) end return string.format("%.14g", v) end
local GLYPHS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇" }
local function glyph(pct)
    for i, g in ipairs(GLYPHS) do if pct < i * 12.5 then return g end end
    return "█"
end

local function project(r, n)
    local function number(v, name)
        local x = tonumber(v)
        if not x then refuse("bad-record", "record " .. n .. " of " .. SOURCE .. " has a " .. name .. " that is not a number", "repair or remove that line of the log") end
        return x
    end
    local function top(list) local l = first(list); return type(l) == "table" and first(l[1]) or {} end
    local residuals, reasons = top(r.top_project_residuals), top(r.top_residual_reasons)
    local total = number(first(r.expected_total_cc, r.project_cc_total, 0), "total")
    local earned = number(first(r.actual_earned_cc, r.project_cc_earned, 0), "earned count")
    local stamp = first(r.timestamp)
    return {
        release = str(first(r.release_version, r.version, "unknown")),
        date = str(first(r.release_date, stamp and str(stamp):match("^[^T]*"), "unknown")),
        commit = str(first(r.source_commit, "unknown")),
        total_cc = total, earned_cc = earned,
        residual_cc = number(first(r.residual_cc, total - earned), "residual"),
        percent_closed = total > 0 and earned / total * 100 or 0,
        worst_spec = str(first(r.max_residual_spec, r.top_residual_spec, residuals.spec_or_obligation_id, "n/a")),
        worst_reason = str(first(r.max_residual_reason, reasons.reason, residuals.reason, "n/a")),
        evidence = str(first(r.evidence_bundle_ref, r.evidence_bundle_hash, "n/a")),
        projection = str(first(r.centicolon_projection_ref, r.centicolon_projection_branch, "n/a")),
        ci_result = str(first(r.ci_result, "n/a")), ci_run_id = str(first(r.ci_run_id, "n/a")),
        trend_glyph = "",
    }
end

local history = {}
if has_bytes(SOURCE) then
    local n = 0
    for line in (fs.read(SOURCE):gsub("\r\n", "\n") .. "\n"):gmatch("([^\n]*)\n") do
        n = n + 1
        if line:find("%S") then
            local ok, r = pcall(json.parse, line)
            if not ok or type(r) ~= "table" or #r > 0 then
                refuse("bad-record", "line " .. n .. " of " .. SOURCE .. " is not a JSON object", "repair or remove that line; the last dashboard was left as it was")
            end
            history[#history + 1] = project(r, n)
        end
    end
end
local COUNT, latest = #history, history[#history]

local closed, residual, windows = {}, {}, {}
for i, h in ipairs(history) do
    closed[i], residual[i] = glyph(h.percent_closed), glyph(100 - h.percent_closed)
    local w = windows[#windows]
    if not w or w.count == WIDTH then
        w = { index = #windows + 1, kind = "closed", start_release = h.release, start_commit = h.commit, count = 0, closed = "", residual = "" }
        windows[#windows + 1] = w
    end
    w.end_release, w.end_commit, w.count = h.release, h.commit, w.count + 1
    w.closed, w.residual = w.closed .. closed[i], w.residual .. residual[i]
end
local strips = {}
for i, w in ipairs(windows) do strips[i] = w.closed .. "\n" end
strips = table.concat(strips)

-- Over the last seven RECORDS: releases are irregular, and seven days can be empty.
local alert, pass_rate, coverage = "unknown", "null", "null"
if latest then
    local passed, sum, from = 0, 0, math.max(1, COUNT - 6)
    for i = from, COUNT do
        if history[i].ci_result == "PASS" then passed = passed + 1 end
        sum = sum + history[i].percent_closed
    end
    local seen = COUNT - from + 1
    pass_rate, coverage = json.encode(passed / seen * 100), json.encode(sum / seen)
    alert = latest.percent_closed < RED and "red" or latest.percent_closed < YELLOW and "yellow" or "green"
end

-- The latest resource sample from tillandsias-metrics. With none, or one that cannot be
-- read, every field is zero so the schema stays the same for its readers.
local metrics = { sample_timestamp = "1970-01-01T00:00:00Z", psi_available = false, source = "tillandsias-metrics::DashboardSnapshot" }
local sample = {}
if has_bytes(METRICS) then
    local ok, m = pcall(function() return json.parse(fs.read(METRICS)) end)
    if ok and type(m) == "table" then sample = m end
end
for _, k in ipairs{ "cpu_percent", "memory_percent", "disk_percent", "disk_read_bytes_per_sec", "disk_write_bytes_per_sec", "disk_iops",
    "disk_io_percent", "cpu_psi_percent", "memory_psi_percent", "io_psi_percent" } do metrics[k] = first(sample[k], 0.0) end
metrics.psi_available = first(sample.psi_available, false) or false
metrics.sample_timestamp = first(sample.sample_timestamp, metrics.sample_timestamp)

-- ONE clock read, every displayed date from it: several could disagree across a minute.
local NOW = set("CONVERGENCE_DASHBOARD_NOW", os.date("!%Y-%m-%dT%H:%M:%SZ"))
local source_shown = SOURCE:sub(1, #ROOT + 1) == ROOT .. "/" and SOURCE:sub(#ROOT + 2) or SOURCE

-- ── the JSON view ───────────────────────────────────────────────────────────
local CONTRACT = [==[
{
  "signature_format": {
    "description": "Each CentiColon signature record is an append-only entry in target/convergence/centicolon-signature.jsonl. The dashboard projects these into the .md and .json artefacts below.",
    "fields": [
      "release_version (semver)",
      "release_date (UTC ISO 8601)",
      "source_commit (git sha)",
      "expected_total_cc (integer)",
      "actual_earned_cc (integer)",
      "residual_cc (integer)",
      "max_residual_spec (spec id)",
      "max_residual_reason (string)",
      "evidence_bundle_ref (path or hash)",
      "ci_result (PASS|FAIL)"
    ]
  },
  "refresh_policy": {
    "cadence": "Local CI may regenerate after every metrics-producing run. Main-branch merges should append a new signature and refresh the dashboard. Releases publish dashboard + signature log + delta + evidence bundle together.",
    "staleness_threshold_hours": 24,
    "stale_marker": "If generated_at is older than staleness_threshold_hours from now, downstream readers SHOULD treat the snapshot as stale and refuse to use it as authoritative."
  },
  "alert_thresholds": {
    "red_below_percent_closed": 90,
    "yellow_below_percent_closed": 95,
    "rationale": "Red signals the implementation has drifted materially from spec; yellow signals an emerging gap; green confirms the residual cc budget is within acceptable bounds."
  },
  "integration": {
    "source_of_truth": "openspec/specs/knowledge-source-of-truth/spec.md",
    "interpretation": "This dashboard is a read-only projection of the evidence semantics defined by knowledge-source-of-truth. The dashboard MUST NOT be hand-edited. To change what is reported, change the upstream signature log, the renderer (scripts/lua/update-convergence-dashboard.lua), or the methodology files (methodology/proximity.yaml, methodology/litmus-centicolon-wiring.yaml).",
    "spec_traceability": "openspec/specs/spec-traceability/spec.md",
    "observability_convergence": "openspec/specs/observability-convergence/spec.md",
    "methodology_accountability": "openspec/specs/methodology-accountability/spec.md"
  },
  "trend_metrics": {
    "pass_rate_7d_description": "Percentage of the most recent 7 signature records whose ci_result is PASS.",
    "coverage_avg_7d_description": "Average percent_closed across the most recent 7 signature records."
  }
}
]==]
-- Assembled by hand so that the keys keep one order and an empty list stays a list.
local function list(t)
    local o = {}
    for i, v in ipairs(t) do o[i] = "    " .. json.encode(v) end
    return #o == 0 and "[]" or "[\n" .. table.concat(o, ",\n") .. "\n  ]"
end
local fields = {
    { "generated_at", json.encode(NOW) }, { "title", json.encode(TITLE) },
    { "series_namespace", json.encode(NAMESPACE) }, { "series_label", json.encode(LABEL) },
    { "source_file", json.encode(source_shown) }, { "record_count", num(COUNT) },
    { "sparkline_closed", json.encode(table.concat(closed)) }, { "sparkline_residual", json.encode(table.concat(residual)) },
    { "alert_level", json.encode(alert) },
    { "alert_thresholds", '{"red_below_percent_closed": ' .. RED .. ', "yellow_below_percent_closed": ' .. YELLOW .. "}" },
    { "trend_metrics", '{"pass_rate_7d_percent": ' .. pass_rate .. ', "coverage_avg_7d_percent": ' .. coverage .. "}" },
    { "metrics", json.encode(metrics) }, { "dashboard_contract", text.trim(CONTRACT) },
    { "trend_windows", list(windows) }, { "latest", latest and json.encode(latest) or "{}" }, { "history", list(history) },
}
local rows = {}
for i, f in ipairs(fields) do rows[i] = '  "' .. f[1] .. '": ' .. f[2] end
local JSON = "{\n" .. table.concat(rows, ",\n") .. "\n}\n"

-- ── the markdown view ───────────────────────────────────────────────────────
local md = {}
local function p(s) md[#md + 1] = s .. "\n" end
p("<!-- @trace spec:observability-convergence, spec:knowledge-source-of-truth, gap:OBS-008 -->")
p("<!-- THIS FILE IS AUTO-GENERATED by scripts/lua/update-convergence-dashboard.lua — DO NOT EDIT. -->")
p("<!-- Last regenerated: " .. NOW:match("^[^T]*") .. " at " .. (NOW:match("T(.*)") or NOW):sub(1, 5) .. " UTC -->\n")
p("# " .. TITLE .. "\n")
p("_Generated at " .. NOW .. " for series `" .. LABEL .. "` (`" .. NAMESPACE .. "`)._\n")
if latest then
    p("_Source: `" .. source_shown .. "` · " .. COUNT .. " signature records · latest release `" .. latest.release .. "` at commit `" .. latest.commit .. "`._\n")
else
    p("_No signature records yet. " .. HINT .. "_\n")
end
p("## Trend Sparklines\n")
p("Each glyph below represents one signature record. The top strip is closed cc (taller = more closed); the residual strip below it is the inverse.\n")
p("```text\n" .. strips .. "```\n")
if latest then
    p("## Latest Signature\n\n| Field | Value |\n|---|---|")
    for _, row in ipairs{
        { "Release", latest.release }, { "Commit", latest.commit }, { "Closed", string.format("%.1f%%", latest.percent_closed) },
        { "Residual cc", num(latest.residual_cc) }, { "Worst spec", latest.worst_spec }, { "Worst reason", latest.worst_reason },
        { "CI result", latest.ci_result },
    } do p("| " .. row[1] .. " | `" .. row[2] .. "` |") end
    p("| Alert level | `" .. alert .. "` (red < " .. RED .. "%, yellow < " .. YELLOW .. "%) |\n")
end
md[#md + 1] = [==[
## Signature Format

Each row in the dashboard projects one record from `target/convergence/centicolon-signature.jsonl`. A signature record is the (metrics + timestamp + evidence-bundle hash) tuple defined by `methodology/proximity.yaml` and `methodology/litmus-centicolon-wiring.yaml`:

- `release_version` — semver string identifying the release the snapshot belongs to.
- `release_date` — UTC ISO 8601 timestamp of when the snapshot was produced.
- `source_commit` — git sha that produced the snapshot.
- `expected_total_cc`, `actual_earned_cc`, `residual_cc` — CentiColon budget, what the evidence earned, and what remains unclosed.
- `max_residual_spec`, `max_residual_reason` — the spec id and reason carrying the largest remaining residual.
- `evidence_bundle_ref` — path or hash of the evidence bundle (`target/convergence/evidence-bundle.json`) that backs the signature.
- `ci_result` — PASS / FAIL of the CI run that produced the snapshot.

## Refresh Policy

The dashboard is regenerated from the signature log every time `update-convergence-dashboard.lua` runs (typically after a metrics-producing CI cycle).

- Local CI may regenerate after any metrics-producing run.
- Committing changes to `TRACES.md` triggers an automatic post-commit dashboard refresh (OBS-008).
- Main-branch merges SHOULD append a new signature and refresh the dashboard.
- Release runs SHOULD publish dashboard + signature log + delta + evidence bundle together.
- The `generated_at` timestamp at the top of this file is the staleness signal. If it is older than 24 hours, downstream consumers SHOULD treat the snapshot as stale.

## Alert Thresholds

| Level | Trigger | Meaning |
|---|---|---|
| `red` | `percent_closed < 90%` | Implementation has drifted materially from spec; investigate immediately. |
| `yellow` | `percent_closed < 95%` | Emerging gap; review residual cc and worst-spec reason. |
| `green` | otherwise | Residual cc within acceptable bounds. |

## Integration & Interpretation

This dashboard is a **read-only projection** of the evidence semantics defined by `openspec/specs/knowledge-source-of-truth/spec.md`. The dashboard MUST NOT be hand-edited. To change what is reported:

- Change the upstream signature log (`target/convergence/centicolon-signature.jsonl`), or
- Change the renderer (`scripts/lua/update-convergence-dashboard.lua`), or
- Change the methodology files (`methodology/proximity.yaml`, `methodology/litmus-centicolon-wiring.yaml`).

Related specs:

- `openspec/specs/knowledge-source-of-truth/spec.md` — authority hierarchy, CRDT-inspired convergence, evidence bundles.
- `openspec/specs/observability-convergence/spec.md` — coverage, latency, staleness, dashboard reporting requirements.
- `openspec/specs/spec-traceability/spec.md` — `@trace spec:<name>` semantics that link signatures to code.
- `openspec/specs/methodology-accountability/spec.md` — CentiColon residual proximity boundary.

Related cheatsheets:

- `docs/cheatsheets/centicolon-dashboard.md` — visual contract, tail compression, anti-gaming rules.
- `cheatsheets/observability/cheatsheet-metrics.md` — metric definitions and aggregation patterns.
- `cheatsheets/runtime/cheatsheet-crdt-overrides.md` — CRDT discipline this dashboard inherits.
]==]
local MD = table.concat(md)

-- ── publish ─────────────────────────────────────────────────────────────────
-- ONLY ON A REAL CHANGE. Both views carry the clock, and a write on every run once left
-- the checkout dirty after every gate. The same content keeps the file and its old stamp.
local function unstamped(s)
    return (("\n" .. s):gsub("\n<!%-%- Last regenerated:[^\n]*", "\nSTAMP"):gsub("\n_Generated at [^\n]*", "\nSTAMP"):gsub('\n  "generated_at": [^\n]*', "\nSTAMP"))
end
local function publish(body, path)
    must("mkdir", "-p", path:match("^(.*)/[^/]*$") or ".")
    if fs.exists(path) and unstamped(fs.read(path)) == unstamped(body) then return end
    fs.write(path .. ".tmp", body)
    must("mv", "-f", path .. ".tmp", path)
end
must("mkdir", "-p", TARGET)
publish(MD, MD_OUT)
publish(JSON, JSON_OUT)
must("cp", MD_OUT, SUMMARY_OUT)

if set("TERMINAL_PREVIEW", "1") == "1" then
    log.raw("[dashboard] " .. LABEL .. ", " .. COUNT .. " signature records")
    log.raw("# " .. TITLE .. "\n\n" .. (latest and "```text\n" .. strips .. "```" or HINT))
end

-- Evidence bundles are kept for 30 days (gap:OBS-012).
local old = run("find", TARGET, "-type", "f", "(", "-name", "evidence-bundle*.json", "-o", "-name", "evidence-bundle*.tar.gz", ")", "-mtime", "+30")
for path in (old.stdout or ""):gmatch("[^\n]+") do
    local r = run("rm", "-f", "--", path)
    log.raw("[dashboard] " .. (r.code == 0 and "deleted an evidence bundle older than 30 days: " or "could not delete: ") .. path)
end
verdict.ok("convergence-dashboard", "records=" .. COUNT .. ":" .. MD_OUT)
