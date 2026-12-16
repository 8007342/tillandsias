-- @trace spec:observability-convergence, order:2708-itkj, order:2894-nn6s
-- @env PATH HOME DASHBOARD_FILE TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- =============================================================================
-- Tillandsias — Evidence Bundle Generator (Lua port of
-- scripts/generate-evidence-bundle.sh, 2708-itkj)
--
-- Collects test results, trace coverage, litmus results, and metrics
-- into a reproducible tarball for convergence validation.
--
-- Usage (tillandsias-plan script run scripts/lua/generate-evidence-bundle.lua -- ...):
--   (no args)              generate the bundle in target/convergence/
--   /path/to/output        specify the output directory
--   --reuse-ci-results     reuse the completed /tmp CI phase logs
--   --litmus-count-fixture=<log:log:...>
--                          print `passed=<n> failed=<n>` for those logs and stop
--                          (the litmus-count parser, for its fixture)
--
-- Output:
--   - evidence-bundle-<timestamp>.tar.gz in target/convergence/
--   - Contains: test-results.json, traces-coverage.json, litmus-results.json,
--               metrics-sample.json, git-commit.txt
--   - stdout: progress, then the bundle path, then the runner's verdict line
--
-- Exit Codes:
--   0 = bundle created successfully
--   1 = cargo test failed
--   2 = trace validation did not run (trace errors it FINDS are recorded, not fatal)
--   3 = output directory creation failed
--
-- Ported faithfully: the litmus PASS/FAIL counting (a `FIELD: n` summary is
-- summed; with none, lines carrying the bare status token are counted), the
-- trace and litmus JSON, the metrics snapshot and the git context. Two
-- differences, both deliberate: a fresh `cargo test` run's output is printed
-- when it ends rather than streamed (the runner captures children), and the
-- dashboard's two evidence keys are rewritten in place as text rather than by
-- jq, so the file's key order is kept. One .sh bug is NOT carried over: on a host
-- without `uptime -p` (macOS) the .sh wrote `"uptime_seconds":        0\n0`
-- (wc's padded 0, then `|| echo 0`), which is not JSON; this writes 0.
-- =============================================================================

-- The POSIX shell, resolved the native-Windows-safe way (2246-fkea).
local SH = require("common.fixture").posix_shell()
local GREEN, YELLOW, RED, NC = "\27[0;32m", "\27[0;33m", "\27[0;31m", "\27[0m"
local function info(s) print(GREEN .. "[evidence]" .. NC .. " " .. s) end
local function errl(s) io.stderr:write(RED .. "[evidence]" .. NC .. " " .. s .. "\n") end

local function run(argv, opts)
    opts = opts or {}
    local r = proc.run{ argv = argv, cwd = opts.cwd, stdin = opts.stdin, timeout_ms = opts.timeout_ms or 300000 }
    return r.stdout or "", (r.status == "exited") and r.code or -1, r.stderr or ""
end
local function read(p)
    local o, c = run({ "cat", p })
    if c ~= 0 then return nil end
    return o
end
local function write(p, body)
    local _, c = run({ "tee", p }, { stdin = body })
    return c == 0
end
local function lines(s)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    if out[#out] == "" then out[#out] = nil end
    return out
end
-- `cmd 2>&1`: one stream, interleaved in time order as the .sh captured it.
-- proc.run refuses `bash -c`, so the redirect goes in through stdin.
local function merged(argv, timeout_ms)
    local q = {}
    for _, a in ipairs(argv) do q[#q + 1] = "'" .. a:gsub("'", "'\\''") .. "'" end
    local o, c = run({ SH, "-s" }, { stdin = "exec 2>&1\nexec " .. table.concat(q, " ") .. "\n", timeout_ms = timeout_ms })
    return o, c
end
local function now_iso() return text.trim((run({ "date", "-u", "+%Y-%m-%dT%H:%M:%SZ" }))) end
local function jstr(s) return json.encode(s) end

-- ── the litmus counters (verbatim semantics of the .sh's awk / grep -Ec) ─────
local function is_space(c) return c ~= "" and c:match("^%s$") ~= nil end
-- sum every `FIELD[ws]*:[ws]*digits` at the start or after whitespace; nil if
-- none. awk re-tests `^` against the REMAINDER after each match, so the first
-- character after a consumed match counts as a line start, exactly as here.
local function sum_field(field, body)
    local total, found = 0, false
    for _, line in ipairs(lines(body)) do
        local rest = line
        while true do
            local hit_s, hit_e, hit_n
            local i = 1
            while true do
                local s, e, num = rest:find(field .. "%s*:%s*(%d+)", i)
                if not s then break end
                if s == 1 or is_space(rest:sub(s - 1, s - 1)) then hit_s, hit_e, hit_n = s, e, num; break end
                i = s + 1
            end
            if not hit_s then break end
            total = total + tonumber(hit_n); found = true
            rest = rest:sub(hit_e + 1)
        end
    end
    return found and total or nil
end
-- lines where STATUS sits at start or after whitespace, followed by space, :, - or end
local function count_status(status, body)
    local n = 0
    for _, line in ipairs(lines(body)) do
        local i, hit = 1, false
        while not hit do
            local s, e = line:find(status, i, true)
            if not s then break end
            local before = s > 1 and line:sub(s - 1, s - 1) or ""
            local after = line:sub(e + 1, e + 1)
            if (before == "" or is_space(before)) and (after == "" or is_space(after) or after == ":" or after == "-") then hit = true end
            i = s + 1
        end
        if hit then n = n + 1 end
    end
    return n
end
local function litmus_count(status, body)
    return sum_field(status, body) or count_status(status, body)
end

-- ── arguments ────────────────────────────────────────────────────────────────
local ROOT = text.trim((run({ "pwd" })))
local OUTPUT_DIR = ROOT .. "/target/convergence"
local REUSE, FIXTURE_FILES = false, nil
for _, a in ipairs(arg) do
    if a == "--reuse-ci-results" then REUSE = true
    elseif a:sub(1, 23) == "--litmus-count-fixture=" then
        FIXTURE_FILES = {}
        for f in (a:sub(24) .. ":"):gmatch("([^:]*):") do if f ~= "" then FIXTURE_FILES[#FIXTURE_FILES + 1] = f end end
    elseif a:sub(1, 1) == "-" then
        io.stderr:write("Unknown flag: " .. a .. "\n")
        verdict.emit("refused:evidence-bundle:unknown-flag:" .. a, 3)
    else OUTPUT_DIR = a end
end

if FIXTURE_FILES then
    if #FIXTURE_FILES == 0 then
        errl("No litmus fixture files provided")
        verdict.emit("refused:evidence-bundle:no-fixture-files", 3)
    end
    local p, f = 0, 0
    for _, file in ipairs(FIXTURE_FILES) do
        local body = read(file) or ""
        p = p + litmus_count("PASS", body)
        f = f + litmus_count("FAIL", body)
    end
    print(string.format("passed=%d failed=%d", p, f))
    verdict.emit("ok:evidence-bundle:litmus-count", 0)
end

local TIMESTAMP = text.trim((run({ "date", "-u", "+%Y%m%d-%H%M%S" })))
local BUNDLE_NAME = "evidence-bundle-" .. TIMESTAMP .. ".tar.gz"
local STAGING = ROOT .. "/target/evidence-staging-" .. TIMESTAMP .. "-" .. tostring(math.random(100000, 999999))
local function cleanup() run({ "rm", "-rf", STAGING }) end
run({ "mkdir", "-p", STAGING, OUTPUT_DIR })
local _, wc = run({ "test", "-w", OUTPUT_DIR })
if wc ~= 0 then
    cleanup(); errl("Cannot write to output directory: " .. OUTPUT_DIR)
    verdict.emit("refused:evidence-bundle:output-dir-unwritable:" .. OUTPUT_DIR, 3)
end
info("Generating evidence bundle (" .. TIMESTAMP .. ")...")

-- ── cargo tests ──────────────────────────────────────────────────────────────
local cargo_log, cargo_rc
if REUSE then
    info("Reusing cargo test results from pre-build CI...")
    cargo_log = read("/tmp/test-check.log")
    if not cargo_log then
        cleanup(); errl("Cannot reuse cargo test results: /tmp/test-check.log is missing")
        verdict.emit("violation:evidence-bundle:no-reusable-cargo-log", 1)
    end
    cargo_rc = 0
else
    info("Running cargo tests...")
    local o, c = merged({ "cargo", "test", "--workspace", "--manifest-path", ROOT .. "/Cargo.toml", "--no-fail-fast" }, 7200000)
    cargo_log = o
    io.write(cargo_log)
    cargo_rc = c
end
write(STAGING .. "/cargo-test-raw.log", cargo_log)
if not (cargo_rc == 0 and cargo_log:find("test result:", 1, true)) then
    cleanup(); errl("Cargo tests failed")
    verdict.emit("violation:evidence-bundle:cargo-test-failed", 1)
end
local suites = 0
for _, l in ipairs(lines(cargo_log)) do if l:find("test result: ok", 1, true) then suites = suites + 1 end end
write(STAGING .. "/test-results.json", table.concat({
    "{",
    '  "test_runner": "cargo",',
    '  "timestamp": "' .. now_iso() .. '",',
    '  "workspace_root": "' .. ROOT .. '",',
    '  "status": "completed",',
    '  "summary": {}',
    "}" }, "\n") .. "\n")
info("Tests completed: " .. suites .. " suites passed")

-- ── traces ───────────────────────────────────────────────────────────────────
info("Validating trace coverage...")
local PLAN = require("common.fixture").plan_binary() or ""
local to = PLAN ~= "" and merged({ PLAN, "script", "run", ROOT .. "/scripts/lua/validate-traces.lua" }, 1800000)
    or "no tillandsias-plan binary"
local trace_out = to:gsub("\n$", "")
-- The status below is PASS when no ERROR: line was printed, and a validator that
-- never ran prints none. Its own verdict line is the evidence that it finished.
if not ("\n" .. trace_out):find("\n%a+:validate%-traces:errors=%d+,warnings=%d+") then
    cleanup(); errl("Trace validation did not run: " .. trace_out:sub(-400))
    verdict.emit("could-not-run:evidence-bundle:validate-traces", 2)
end
local terr, twarn = 0, 0
for _, l in ipairs(lines(trace_out)) do
    if l:sub(1, 6) == "ERROR:" then terr = terr + 1 end
    if l:sub(1, 5) == "WARN:" then twarn = twarn + 1 end
end
write(STAGING .. "/traces-coverage.json", table.concat({
    "{",
    '  "validator": "validate-traces.lua",',
    '  "timestamp": "' .. now_iso() .. '",',
    '  "errors": ' .. terr .. ",",
    '  "warnings": ' .. twarn .. ",",
    '  "status": ' .. (terr == 0 and '"PASS"' or '"FAIL"') .. ",",
    '  "details": ' .. jstr(trace_out .. "\n"),
    "}" }, "\n") .. "\n")
info("Trace validation complete: " .. terr .. " errors, " .. twarn .. " warnings")

-- ── litmus ───────────────────────────────────────────────────────────────────
local sources, litmus_out = {}, ""
if REUSE then
    info("Reusing completed CI litmus phase logs...")
    local pre, post = read("/tmp/litmus-pre-build.log"), read("/tmp/litmus-post-build.log")
    if not pre or not post then
        cleanup(); errl("Cannot reuse litmus results: pre-build or post-build phase log is missing")
        verdict.emit("violation:evidence-bundle:no-reusable-litmus-logs", 1)
    end
    sources = { pre, post }
    local rt = read("/tmp/litmus-runtime.log")
    if rt then sources[#sources + 1] = rt end
    litmus_out = table.concat(sources, "")
else
    info("Running litmus tests...")
    local o = merged({ SH, ROOT .. "/scripts/run-litmus-test.sh" }, 7200000)
    sources = { o }
    litmus_out = o
    write(STAGING .. "/litmus-run.log", litmus_out)
end
local lp, lf = 0, 0
for _, body in ipairs(sources) do lp = lp + litmus_count("PASS", body); lf = lf + litmus_count("FAIL", body) end
local lo = lines((litmus_out:gsub("\n$", "")))
local tail = {}
for i = math.max(1, #lo - 19), #lo do tail[#tail + 1] = lo[i] end
write(STAGING .. "/litmus-results.json", table.concat({
    "{",
    '  "test_framework": "litmus-convergence",',
    '  "timestamp": "' .. now_iso() .. '",',
    '  "tests_passed": ' .. lp .. ",",
    '  "tests_failed": ' .. lf .. ",",
    '  "status": ' .. (lf == 0 and '"PASS"' or '"FAIL"') .. ",",
    '  "summary": ' .. jstr(table.concat(tail, "\n") .. "\n"),
    "}" }, "\n") .. "\n")
info("Litmus tests complete: " .. lp .. " passed, " .. lf .. " failed")

-- ── metrics snapshot ─────────────────────────────────────────────────────────
info("Capturing metrics snapshot...")
local function one(argv, default)
    local o, c = run(argv)
    o = text.trim(o)
    if c ~= 0 or o == "" then return default end
    return o
end
local up_o, up_c = run({ "uptime", "-p" })
local uptime_chars = (up_c == 0) and #up_o or 0
local function du_mb(p)
    local o, c = run({ "du", "-sm", p }, { timeout_ms = 600000 })
    return (c == 0 and o:match("^(%d+)")) or "0"
end
local _, tc = run({ "test", "-d", ROOT .. "/target" })
local _, mc = run({ "test", "-f", ROOT .. "/target/x86_64-unknown-linux-musl/release/tillandsias-headless" })
write(STAGING .. "/metrics-sample.json", table.concat({
    "{",
    '  "timestamp": "' .. now_iso() .. '",',
    '  "bundle_timestamp": "' .. TIMESTAMP .. '",',
    '  "system": {',
    '    "hostname": "' .. one({ "hostname", "-s" }, "unknown") .. '",',
    '    "kernel": "' .. one({ "uname", "-r" }, "unknown") .. '",',
    '    "uptime_seconds": ' .. uptime_chars,
    "  },",
    '  "workspace": {',
    '    "root": "' .. ROOT .. '",',
    '    "size_mb": ' .. du_mb(ROOT) .. ",",
    '    "target_size_mb": ' .. du_mb(ROOT .. "/target"),
    "  },",
    '  "build_artifacts": {',
    '    "cargo_target_exists": ' .. (tc == 0 and "true" or "false") .. ",",
    '    "musl_build_exists": ' .. (mc == 0 and "true" or "false"),
    "  }",
    "}" }, "\n") .. "\n")
info("Metrics snapshot captured")

-- ── git context ──────────────────────────────────────────────────────────────
info("Capturing git context...")
local function g(args, default)
    local argv = { "git", "-C", ROOT }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local o, c = run(argv)
    if c ~= 0 then return default end
    return (o:gsub("\n$", ""))
end
write(STAGING .. "/git-commit.txt", table.concat({
    "# Git Context",
    "timestamp: " .. now_iso(),
    "commit: " .. g({ "rev-parse", "HEAD" }, "unknown"),
    "branch: " .. g({ "rev-parse", "--abbrev-ref", "HEAD" }, "unknown"),
    "tag: " .. g({ "describe", "--tags", "--always" }, "unknown"),
    "",
    "# Recent Commits",
    g({ "log", "--oneline", "-10" }, "(git history unavailable)"),
    "",
    "# Modified Files",
    g({ "status", "--short" }, "(git status unavailable)"),
}, "\n") .. "\n")
info("Git context captured")

-- ── package ──────────────────────────────────────────────────────────────────
info("Packaging evidence bundle...")
local BUNDLE = OUTPUT_DIR .. "/" .. BUNDLE_NAME
local _, tarc, tare = run({ "tar", "czf", BUNDLE, "test-results.json", "traces-coverage.json", "litmus-results.json",
    "metrics-sample.json", "git-commit.txt" }, { cwd = STAGING })
cleanup()
if tarc ~= 0 then
    errl("Packaging failed: " .. tare)
    verdict.emit("refused:evidence-bundle:tar-failed", 3)
end
local size = (run({ "du", "-h", BUNDLE })):match("^(%S+)") or "?"
info("Evidence bundle created: " .. BUNDLE_NAME .. " (" .. size .. ")")
info("Location: " .. BUNDLE)

-- The dashboard, when it carries the key: rewrite the two evidence fields as
-- text, so its key order is kept (jq rewrote it; json.encode would sort it).
local DASHBOARD_FILE = env.get("DASHBOARD_FILE") or ""
if DASHBOARD_FILE == "" then DASHBOARD_FILE = ROOT .. "/target/convergence/centicolon-dashboard.json" end
local dash = read(DASHBOARD_FILE)
if dash and dash:find('"evidence_bundle_path"', 1, true) then
    local ok = pcall(json.parse, dash)
    if ok then
        local ts = now_iso()
        local new = dash:gsub('("evidence_bundle_path"%s*:%s*)"[^"]*"', function(k) return k .. jstr(BUNDLE) end, 1)
        if new:find('"evidence_bundle_generated"', 1, true) then
            new = new:gsub('("evidence_bundle_generated"%s*:%s*)"[^"]*"', function(k) return k .. jstr(ts) end, 1)
        else
            new = new:gsub("}%s*$", ',\n  "evidence_bundle_generated": ' .. jstr(ts) .. "\n}\n", 1)
        end
        if write(DASHBOARD_FILE, new) then info("Dashboard updated with evidence bundle reference") end
    end
end

info("Evidence bundle generation complete")
print(BUNDLE)
verdict.emit("ok:evidence-bundle:" .. BUNDLE_NAME, 0)
